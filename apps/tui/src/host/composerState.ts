import * as NodeCrypto from "node:crypto";
import * as NodeFSP from "node:fs/promises";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import {
  COMPOSER_CONTEXT_LABEL_MAX_CHARS,
  DEFAULT_SERVER_SETTINGS,
  PROVIDER_SEND_TURN_MAX_ATTACHMENTS,
  type AssistantCitation,
  type EffortDisplay,
  type KnownComposerContextRecord,
  type MessageId,
  type ModelSelection,
  type OrchestrationThread,
  ProjectId,
  type ProviderInteractionMode,
  type RuntimeMode,
  type ServerProvider,
  type ServerSettings,
  type UsageLimitSourceSnapshots,
  type ThreadEnvMode,
  type ThreadId,
  type VcsListRefsResult,
  type VcsRef,
} from "@hal-c2/contracts";
import { selectionStaleRefusal, type SelectionStale } from "@hal-c2/client-runtime/operations";
import { offeredCompaction, waitsForCompaction } from "@hal-c2/client-runtime/state/compact-offer";
import { createModelSelection, modelSelectionsEqual } from "@hal-c2/shared/model";
import { projectDefaultModel, resolveProjectSettings } from "@hal-c2/shared/projectSettings";
import {
  collectLimitAccounts,
  collectLimitNotices,
  collectLimitPools,
  formatResetsIn,
  type LimitAccount,
  type LimitPoolMember,
  hasProviderUsageLimits,
  isUsageLimitsCommand,
  remainingPercent,
  USAGE_LIMITS_COMMAND,
  withUsageLimitsCommands,
} from "@hal-c2/shared/usageLimits";
import { truncate } from "@hal-c2/shared/String";
import type { PropertyMap } from "opentui-qml";

import { derivePendingApprovals } from "../approvals.ts";
import { readProjectFile } from "../projectActions.ts";
import {
  extractPastedImagePath,
  findPromptImagePathLines,
  imageExtensionForMimeType,
  imageMimeTypeForPath,
  prepareComposerImage,
  prepareComposerImageBytes,
  replacePromptLines,
  unreadableImage,
  type ComposerImageAttachment,
  type ImageDecoder,
} from "../composerAttachments.ts";
import {
  COMPOSER_MAX_EDITOR_ROWS,
  COMPOSER_MIN_EDITOR_ROWS,
  countWrappedComposerLines,
} from "../layout.ts";
import type { TuiClient, TuiCreateThreadInput, TuiSendIds } from "../connection.ts";
import { formatTokens } from "../contextWindow.ts";
import { pathLine, printable } from "../controlCharacters.ts";
import { clip, oneLine, plainLines, wrapCells } from "../format.ts";
import { type GoalControls, goalControls } from "../goal.ts";
import { CONTINUE_PROMPT, limitedRun } from "../limitedThread.ts";
import {
  drawnMessageText,
  isSideChat,
  isSubagentThread,
  projectLabel,
  type TuiProjectShell,
  type TuiQueuedMessage,
  type TuiThreadExtras,
  type TuiThreadShell,
} from "../orchestrationV2Adapter.ts";
import {
  checkoutsOf,
  machinesOf,
  organizeProjects,
  projectScopes,
  scopeNames,
  type ProjectPinning,
} from "./projectCheckouts.ts";
import {
  getReasoningEffort,
  interactionModeLabel,
  RUNTIME_MODE_META,
  RUNTIME_MODES,
  runtimeModeLabel,
} from "../controls.ts";
import { placeNewThread } from "../loadBalancing.ts";
import { sentByOther } from "../sentByOthers.ts";
import {
  defaultModelSlug,
  effortReadout,
  fallbackModelSlug,
  modelOptionStates,
  isModelFavorite,
  isModelHidden,
  flattenModelOptions,
  modelPickerRows,
  modelsBehindUpdates,
  modelSelectionForOption,
  nextPick,
  ownChangeAhead,
  pickOn,
  promptEffort,
  providerName,
  providerReady,
  reasoningChoicesForSelection,
  resolveModelSelection,
  standingBase,
  standAt,
  steppedEffort,
  withModelSelectionOption,
  withoutUltrathinkPrefix,
  type EffortBars,
  type ModelOption,
  type OwnSelectionChange,
  type ThreadPick,
  type ModelOptionState,
} from "../models.ts";
import { withoutFileLinks } from "../fileMentions.ts";
import { parseThreadReference } from "../threadLinks.ts";
import {
  matchModels,
  namedBy,
  modelChip,
  modelMentions,
  modelsIn,
  type ModelMention,
} from "../modelMentions.ts";
import {
  idOnItsMachine,
  modelsInProject,
  providersInProject,
  providerSwitches,
  type ProviderSwitches,
} from "../projectProviders.ts";
import {
  newThreadValidationMessage,
  resolveInitialBranch,
  resolveNewThreadBranchSelection,
  resolveNewThreadContext,
  validateNewThread,
  type NewThreadWorkspaceMode,
} from "../newThread.logic.ts";
import {
  normalizeEditedPrompt,
  resolveEditorCommand,
  type EditorCommand,
} from "../promptEditor.ts";
import type { Selection } from "../sidebar.logic.ts";
import type { Store } from "../store.ts";
import type { OutboxUpload } from "./outbox.ts";
import {
  createUploads,
  type LocalFile,
  type OutgoingMessage,
  type Uploads,
  WAIT_FOR_UPLOADS,
} from "./uploads.ts";
import { formatUpcomingTimestamp, type TimestampFormat } from "../timestampFormat.ts";
import {
  fitHint,
  CLEAR_GOAL,
  DEFAULT_KEY_NAMES,
  keyPair,
  type KeyNameOf,
  RESUME_GOAL,
  SEND_AND_START_NEW,
} from "../keymap.ts";
import { readableColour, THEME, type Palette } from "../theme.ts";
import { isWorking } from "../timeline.ts";
import { derivePendingUserInputs } from "../userInput.ts";
import {
  afterEdit,
  attachmentCount,
  contentOf,
  draftOfMessage,
  editChanges,
  EMPTY_DRAFT,
  giveTo,
  holdsAnything,
  mergeDrafts,
  messageOf,
  threadsElsewhere,
  withoutAttachment,
  withoutSent,
  type Draft,
  type DraftCitation,
  type DraftContent,
  type DraftFile,
  type DraftMessage,
} from "./draft.ts";
import { openMentionMenu } from "./mentionMenu.ts";
import { openPullRequestMenu } from "./pullRequestMenu.ts";
import type { CopiedImage } from "./copiedImages.ts";
import { createFallbackDismissals, spentDefaultKey } from "./fallbackDismissals.ts";
import { composerSurfaceWidth, type TuiMode } from "./layoutState.ts";
import { linkedThreads } from "./linkedThread.ts";
import { memoryMutedThreads, type MutedThreadsStore } from "./mutedThreads.ts";
import { liftItem, nestItem, newLineInList, type EditPrompt } from "./promptLists.ts";
import { createPromptStash, type PromptStashStore, type StashPrompt } from "./promptStash.ts";
import { answerInTime, SendUnanswered } from "./sendDeadline.ts";
import { type SentAttachment, sendingAttachments } from "./sentAttachments.ts";
import { limitColour } from "./sections/usageLimits.ts";
import { idFromKey, projectKey, threadKey } from "./sidebarState.ts";
import { SIDE_CHAT_COMMANDS, type SideChats, sideQuestion, START_SIDE_CHAT } from "./sideChats.ts";
import { chunk, plainText, styled, type StyledText } from "./styledText.ts";

// The composer, its pickers and the new-thread flow. Owns the drafts (per
// target), the per-thread control overrides and the one select overlay, and
// publishes them as `composer`, `newThread` and `select`. Ported from
// ChatView's composer handlers; statuses read exactly as they did there.

/** Below this composer width the footer keeps only the model and the primary action. */
const COMPACT_SURFACE_WIDTH = 64;
/** ChatComposer's attachment chip width (plus one cell between chips). */
const ATTACHMENT_CHIP_WIDTH = 14;

/** HAL-C2's own "/clear": answered here, and the thread's next message starts over. */
const FRESH_COMMAND = {
  name: "clear",
  description: "Start a fresh session with the next message",
};

/** Whether "/<name>" is one of the commands that ask in a side chat. */
const sideCommand = (name: string) =>
  SIDE_CHAT_COMMANDS.some((command) => command.name === name.toLowerCase());

/** Do what the mode's key does. An agent's own commands of these names give way to them. */
const MODE_COMMANDS = [
  { name: "plan", description: "Switch the thread to planning", mode: "plan" },
  { name: "default", description: "Switch the thread back to building", mode: "default" },
] as const;

export interface ComposerOptions {
  readonly client: TuiClient;
  readonly store: Store;
  readonly state: PropertyMap;
  readonly mode: () => TuiMode;
  readonly setMode: (mode: TuiMode) => void;
  readonly chatWidth: () => number;
  /** Whether the plugin that serves a project's pull requests is off: "#" lists none then. */
  readonly pullRequestsOff?: (projectId: string) => boolean;
  /** "Add project" in the new thread's project picker. */
  readonly addProject?: () => void;
  /** `VISUAL` / `EDITOR` for Ctrl+G. */
  readonly env: { readonly VISUAL?: string | undefined; readonly EDITOR?: string | undefined };
  readonly homeDir: string;
  /** Run the editor on a file and resolve when it exits (the entry suspends the renderer). */
  readonly runEditor: (command: EditorCommand, file: string) => Promise<void>;
  /** Read an image the user pasted as an absolute local path. */
  readonly readLocalImage: (path: string) => Promise<Uint8Array>;
  /** Open a file of this machine to upload it. */
  readonly openLocalFile?: (path: string) => Promise<LocalFile>;
  readonly decodeImage?: ImageDecoder;
  /** The host completed the prompt's text (a picked command, skill or file): the cursor follows. */
  readonly onTextCompleted?: (text: string) => void;
  /** Pastes into the prompt at its cursor; returns the text ahead of it, null without a prompt. */
  readonly pasteAtCursor?: (text: string) => string | null;
  /** The images a paste of this text stands for, copied here from a message; null for none. */
  readonly copiedImages?: (text: string) => ReadonlyArray<CopiedImage> | null;
  /** Edits the prompt around its cursor; false when the edit has nothing to do there. */
  readonly editAtCursor?: (edit: EditPrompt) => boolean;
  /** A new-thread draft opened or closed: the sidebar row and the page follow it. */
  readonly onDraftChange?: () => void;
  /** How the composer names the effort: its word, or rising bars (Settings' effort display). */
  readonly effortDisplay?: () => EffortDisplay;
  /** The editor's rows or the composer's other rows changed: the layout follows. */
  readonly onRowsChange?: (rows: number) => void;
  /** The user stopped this turn from here (its work stays open in the timeline). */
  readonly onInterrupt?: (turnId: string) => void;
  /** The host's clock, for when a limit window resets. */
  readonly nowMs?: () => number;
  /** The environment the client is on, for what this device keeps per machine. */
  readonly environmentId?: () => string | null;
  readonly timestampFormat?: () => TimestampFormat;
  /** Runs `run` after `ms`, returning its cancel; without it a send waits as long as it takes. */
  readonly after?: (ms: number, run: () => void) => () => void;
  /** Where this device keeps the fallback notices it dismissed (default: this run only). */
  readonly dismissedFallbacks?: MutedThreadsStore;
  /** The prompts this device set aside; without it nothing can be stashed. */
  readonly promptStash?: PromptStashStore;
  /** The connection to the environment is lost: nothing can be sent. */
  readonly offline?: () => boolean;
  /** The thread's MC can start a fresh session in it: "/clear" is offered there. */
  readonly startsFresh?: (threadId: string) => boolean;
  /** Side chats beside the open thread (`sideChats.ts`). */
  readonly sideChats?: Pick<SideChats, "has" | "refusal" | "offered" | "open" | "sending">;
  /** The popover's inner width and content rows; an open picker windows to them. */
  readonly popover?: () => { readonly width: number; readonly maxRows: number };
  /** How the picker's hint spells the chord that runs `action` there (keymap.json included); null when none does. */
  readonly selectKey?: (action: string) => string | null;
  /** The keys as they are bound now, for the text that names one. */
  readonly keyName?: KeyNameOf;
  /** Pins a project from its row in a picker. */
  readonly pinning?: ProjectPinning;
  /** What a subagent of the open thread asks, and whether the composer shows it. */
  readonly childQuestion?: () => { readonly text: string; readonly open: boolean } | null;
  /** The agent's open question (not set aside), which the composer answers. */
  readonly question?: () => {
    readonly visibleOptions: number;
    readonly primary: string;
    /** Enter would answer the question shown; the button is dim otherwise. */
    readonly ready: boolean;
    /** The files attached to its answer. */
    readonly files: ReadonlyArray<DraftFile>;
  } | null;
  /**
   * Declines the approvals the open thread waits on, before a message that redirects the
   * agent; null when none waits. Rejects when one could not be declined: nothing is sent then.
   */
  readonly declineApprovals?: () => Promise<void> | null;
  /** The files on the answers begun, and the way for the open question's answer to take one. */
  readonly answers?: {
    readonly files: () => ReadonlyArray<{ readonly file: DraftFile; readonly threadId: string }>;
    /** The open question, null with none open or one that takes no file. */
    readonly open: () => AnswerOwner | null;
    /** False when `to` is not the open question any more. */
    readonly attach: (file: DraftFile, to: AnswerOwner) => boolean;
  };
  /** Asks for a line of text in the prompt's place. */
  readonly ask?: (spec: {
    readonly label: string;
    readonly placeholder: string;
    readonly onSubmit: (text: string) => void;
  }) => void;
  /** A message began or stopped waiting for its files, or one of them moved on. */
  readonly onUploads?: () => void;
  /** The models a message can name changed. */
  readonly onModels?: () => void;
  /** Opens the settings of one provider. */
  readonly openProvider?: (instanceId: string) => void;
  /** Attachment chips carry an 8×3 preview (the terminal draws inline images). */
  readonly inlineImages?: boolean;
  readonly palette?: Palette;
  /** The Space page the prompt writes to while one is open (`spaceState.ts`), else null. */
  readonly page?: () => ComposerPage | null;
  /** What `kept` gave when the client last left this environment. */
  readonly kept?: KeptDrafts | undefined;
}

/**
 * A Space page as the prompt's target. The prompt keeps its own draft, model, modes and
 * project for each page; the page decides what the words become (a block, a chart, an ask).
 */
export interface ComposerPage {
  /** A slide deck's prompt only asks an agent; a page's writes on it too. */
  readonly on: "page" | "deck";
  /** Its draft's key, never a thread's. */
  readonly key: string;
  readonly title: string;
  /** What plain words write, as "writes a paragraph" (or what "/" chose). */
  readonly writes: string;
  /** The machine it is on, where an ask runs and its files go; null for this environment. */
  readonly machineId: string | null;
  /** Its agent is running or stopping: Esc in an empty prompt stops it. */
  readonly agentActive: boolean;
  /** Where an ask runs unless the user picks another project (null: nowhere yet). */
  readonly defaultProjectId: string | null;
  /** The projects an ask can run in: this MC's. */
  readonly projects: () => ReadonlyArray<{
    readonly id: string;
    readonly title: string;
    readonly archived?: boolean;
  }>;
  /** What "/" offers: the kinds of block, and "Visualize". */
  readonly kinds: ReadonlyArray<{ readonly label: string; readonly value: string }>;
  /** A kind was picked: what the prompt then starts with ("" for none), or null when the page asks itself. */
  readonly chooseKind: (value: string) => string | null;
  /** Writes or asks what the prompt holds; resolves to why it was refused, or null. */
  readonly submit: (prompt: PagePrompt) => Promise<string | null>;
  readonly stop: () => void;
  /** Esc with nothing to clear or stop: the page's keys again. */
  readonly leave: () => void;
}

/** What the page's prompt sends: its words, and what an ask runs with. */
export interface PagePrompt {
  readonly text: string;
  readonly attachments: DraftMessage["attachments"];
  /** The threads it mentions, which `text` ends with links to; `mentions` when there are any. */
  readonly context?: DraftMessage["context"];
  readonly mentions?: boolean;
  readonly projectId: string | null;
  readonly modelSelection: ModelSelection | null;
  readonly runtimeMode: RuntimeMode;
  readonly interactionMode: ProviderInteractionMode;
}

/** One attachment chip: `id` is the path the image came from, `name` its file name. */
export interface TuiComposerAttachment {
  readonly id: string;
  readonly name: string;
  /** The chip's caption, clipped to the chip. */
  readonly label: string;
  /** A file that did not reach the MC: a click uploads it again instead of removing it. */
  readonly failed: boolean;
  /** The chip's preview when the terminal draws inline images. */
  readonly image: { readonly source: Uint8Array } | null;
}

/** The checkout under the composer (ComposerDock); `pickable` opens the pickers on click. */
export interface TuiComposerContext {
  readonly workspace: string;
  readonly branch: string;
  readonly pickable: boolean;
}

/** Published under `newThread` (null when no draft is open): the draft's project and workspace. */
export interface TuiNewThreadState {
  readonly draftId: string;
  /** Null when there is no project to start in yet. */
  readonly projectKey: string | null;
  readonly projectName: string | null;
  readonly workspaceMode: NewThreadWorkspaceMode;
  /** "New worktree", "Current worktree" or "Project workspace". */
  readonly workspaceLabel: string;
  /** The base branch (new worktree) or the branch the thread works on. */
  readonly branch: string | null;
  readonly worktreePath: string | null;
  readonly refsStatus: "loading" | "ready" | "empty" | "error";
  /** The project is a plain folder: no branch or worktree can be chosen (upstream #21404). */
  readonly plainFolder: boolean;
  readonly refs: ReadonlyArray<{
    readonly name: string;
    readonly current: boolean;
    readonly worktreePath: string | null;
    readonly selected: boolean;
  }>;
  /** A branch switch or the create call is in flight. */
  readonly pending: boolean;
}

/** Published under `composer` (the desktop contract's names plus the terminal's extras). */
export interface TuiComposerState {
  readonly target: string | null;
  readonly routeKind: "server" | "draft";
  readonly text: string;
  readonly cursor: number;
  readonly attachments: ReadonlyArray<TuiComposerAttachment>;
  readonly placeholder: string;
  readonly canSend: boolean;
  readonly isRunning: boolean;
  /** A send is on its way, from any draft: the composer takes no other until it lands. */
  readonly isSendBusy: boolean;
  /** The shown draft's own send is on its way (the timeline's "Sending…"). */
  readonly isSending: boolean;
  readonly pendingApprovalCount: number;
  readonly pendingUserInputCount: number;
  readonly primaryAction: "Send" | "Stop" | "Submit answer";
  readonly selectedInstanceId: string | null;
  readonly selectedModel: string | null;
  readonly effort: string | null;
  /** The effort as rising bars, when the effort display shows bars and the level is one. */
  readonly effortBars: EffortBars | null;
  /** The selected model's provider options (effort, toggles) with their values. */
  readonly options: ReadonlyArray<ModelOptionState>;
  readonly interactionMode: ProviderInteractionMode;
  readonly interactionModeLabel: string;
  readonly runtimeMode: RuntimeMode;
  readonly runtimeModeLabel: string;
  readonly runtimeModes: ReadonlyArray<{ value: string; label: string; description: string }>;
  /**
   * The footer names the permissions whenever the prompt has a thread,
   * a new thread or a page to run in — the default included, so choosing
   * the default still shows that the choice landed. (Upstream #25869
   * named them only when they differed from the default.)
   */
  readonly namesAccess: boolean;
  /** The prompt's project's containment tier (Settings → Projects). */
  readonly sandboxed: boolean;
  /** Why the project's MC cannot sandbox its agents ("" when it can). */
  readonly sandboxReason: string;
  readonly sandboxTier: "off" | "os" | "microvm";
  /** The footer shows only the model and the primary action. */
  readonly compact: boolean;
  /** The composer box's width, centred in the conversation column. */
  readonly surfaceWidth: number;
  /** The editor has the keys; otherwise its row reads as `caption`. */
  readonly inputFocused: boolean;
  /** An open question sits in the composer and the primary action submits it. */
  readonly answering: boolean;
  /** The editor row while the editor does not have the keys. */
  readonly caption: StyledText;
  /** Files referenced with "@", as chips (a click removes one, and its `@path` from the text). */
  readonly references: ReadonlyArray<{ readonly path: string; readonly label: string }>;
  /** Models the text names, as chips (a click removes one, and its reference from the text). */
  readonly models: ReadonlyArray<{ readonly token: string; readonly label: string }>;
  /** Context chips (terminal output, diff notes): a click removes one before sending. */
  readonly contexts: ReadonlyArray<{
    readonly id: string;
    readonly kind: string;
    readonly label: string;
  }>;
  /** Quoted parts of earlier replies: a click on the label comments, on the cross removes. */
  readonly citations: ReadonlyArray<{
    readonly id: string;
    readonly label: string;
    readonly commented: boolean;
  }>;
  /** The chips that fit, and "+N more" for the rest (or ""). */
  readonly visibleAttachments: ReadonlyArray<TuiComposerAttachment>;
  readonly moreAttachments: string;
  /** The footer's controls and primary action, styled like ComposerFooter's chips. */
  readonly footer: {
    readonly model: StyledText;
    readonly effort: StyledText;
    readonly access: StyledText;
    readonly mode: StyledText;
    readonly compactModel: StyledText;
    /** "Compact 140k", or "Keep 140k" switched off: what the next message does with a long idle thread. */
    readonly compact: StyledText | null;
    readonly showOptions: boolean;
    readonly primary: StyledText;
  };
  readonly context: TuiComposerContext | null;
  /** The selected provider is disabled or signed out: what is wrong and how to fix it. */
  readonly notice: string | null;
  /** The notice wrapped to the composer, one entry per row. */
  readonly noticeLines: ReadonlyArray<string>;
  /**
   * A subagent waits on the user: what for, and the button that answers its question here, or
   * opens its thread. Null while its question is open in the composer.
   */
  readonly childRequest: {
    readonly text: string;
    readonly open: string;
    readonly action: "userInput.reopen" | "thread.open";
    readonly payload: { readonly key: string };
  } | null;
  /**
   * The new thread starts on the fallback model because the default is out of usage: the
   * text wrapped to the composer, its last row (or "") the one that holds the actions.
   */
  readonly fallback: {
    readonly lines: ReadonlyArray<string>;
    readonly lastLine: string;
    /** The action that goes back to the default, as "Use GPT-6.1 Sol". */
    readonly use: string;
  } | null;
  /** What "/usage-limits" answered, until the next message is sent: one entry per row. */
  readonly limitLines: ReadonlyArray<string>;
  /** The same rows as they are drawn, each account's limits in its own colour. */
  readonly limitRows: ReadonlyArray<StyledText>;
  /** The next message starts a fresh session ("/clear"), until it is sent or dismissed. */
  readonly freshNotice: string | null;
  /** Rows besides the editor: borders, footer, question, attachments, context row. */
  readonly chromeRows: number;
  /** Editor height in rows: grows with the text from 3 to 8, or as set by Ctrl+Up / Ctrl+Down. */
  readonly rows: number;
}

export type TuiSelectKind =
  | "model"
  | "reasoning"
  | "runtime"
  | "workspace"
  | "branch"
  | "project-scope"
  /** A choice another controller asks for (`Composer.pick`). */
  | "choice";

/** Published under `select`: the one open picker (or `{ open: false }`). */
export interface TuiSelectState {
  readonly open: boolean;
  readonly kind: TuiSelectKind | null;
  readonly title: string;
  /** The keys after the title, as many as fit its row. */
  readonly hint: string;
  readonly status: "loading" | "ready" | "empty" | "error";
  readonly options: ReadonlyArray<{
    readonly label: string;
    readonly description: string;
    /** Listed but not choosable. */
    readonly disabled?: boolean;
    /** Whether it is part of the choice, in a picker that takes several. */
    readonly checked?: boolean;
  }>;
  readonly index: number;
  /** The picker has a search field; `query` is what was typed into it. */
  readonly searchable: boolean;
  readonly query: string;
  /** What the list reads while it has no option to show. */
  readonly emptyText: string;
  /**
   * The options in view, as SelectOverlay draws them: a window around the
   * highlighted one, each its marked name over its description (when that
   * says more than the name).
   */
  readonly rows: ReadonlyArray<{
    readonly index: number;
    readonly active: boolean;
    readonly name: StyledText;
    readonly description: StyledText | null;
  }>;
  /** The lines in view of the highlighted option's detail, wrapped to the picker. */
  readonly detail: ReadonlyArray<string>;
  /** Which of the detail's lines those are, and the keys for the rest; "" when all show. */
  readonly detailMore: string;
}

/** The question an answer is for. */
export interface AnswerOwner {
  readonly threadId: string;
  /** The request by its key: asked again, one can have the id it had. */
  readonly requestKey: string;
  readonly questionId: string;
}

/** The text of one question's answer. */
export interface AnswerField {
  /** Null once the question is no longer the open one. */
  readonly text: () => string | null;
  /** Does nothing once the question is no longer the open one. */
  readonly set: (text: string) => void;
}

/** What a composer holds that is not in a thread yet: a later one on the same environment starts with it. */
export interface KeptDrafts {
  readonly drafts: ReadonlyMap<string, Draft>;
  readonly newDraft: NewDraft | null;
  /** The new-thread drafts that are not the open one. */
  readonly waiting: ReadonlyArray<WaitingDraft>;
  /** Messages the MC was asked to take and never answered for: it may have them. */
  readonly unsettled: ReadonlyArray<UnsettledSend>;
}

/** A pull request checked out for a thread that is not started yet (`thread.new`'s `checkout`). */
export interface DraftCheckout {
  /** The id the checkout was made for: the MC links the pull request to the thread with it. */
  readonly threadId: ThreadId;
  readonly branch: string;
  readonly worktreePath: string | null;
}

interface NewDraft {
  readonly draftId: string;
  /** The selection it was opened over (another one closes it); null: the first one there is. */
  readonly originKey: string | null;
  readonly projectId: string | null;
  /** The user's picks on this draft. Unset follows the project the draft is in. */
  readonly pickedModel?: ModelSelection;
  readonly pickedRuntime?: RuntimeMode;
  /** The model of the thread that was open: what a project with no default starts on. */
  readonly carriedModel: ModelSelection | null;
  /**
   * The accounts of the project's machine, asked of a cluster member; null while
   * the answer is out, unset where this machine's own list holds.
   */
  readonly providersThere?: ReadonlyArray<ServerProvider> | null | "unasked" | undefined;
  readonly interactionMode: ProviderInteractionMode;
  readonly workspaceMode: NewThreadWorkspaceMode;
  readonly branch: string | null;
  readonly worktreePath: string | null;
  /** The selected thread's worktree, restored when switching back to "current". */
  readonly contextWorktreePath: string | null;
  readonly refs: ReadonlyArray<VcsRef>;
  readonly refsStatus: TuiNewThreadState["refsStatus"];
  /** Set once the project's folder is known not to be a Git repository. */
  readonly plainFolder?: boolean;
  /** The workspace asked for before the folder turned out to be plain, for a clone still filling it. */
  readonly modeBeforePlain?: NewThreadWorkspaceMode | undefined;
  /** The MC is cloning the project's repository: its branches come when that ends. */
  readonly cloning?: boolean;
  /** The user picked the workspace: the project file's default no longer applies. */
  readonly workspaceChosen?: boolean;
  /**
   * The user chose its workspace or branch among this machine's: the thread
   * starts here, not on whichever machine has the most room.
   */
  readonly tied: boolean;
  /** What the draft was opened on; its thread keeps the branch, listed or not. */
  readonly checkout?: DraftCheckout | undefined;
  /** Sent: its thread is being made, which takes as long as its worktree does. */
  readonly sending?: boolean;
  /** The id its thread is being made under, once it is sent. */
  readonly threadId?: string;
}

/**
 * A new thread's draft that is not the open one: its start failed after the user moved on, or
 * the user went elsewhere. The thread list has a row for it.
 */
interface WaitingDraft {
  readonly draft: NewDraft;
  readonly content: Draft;
}

/** What opens a menu of what the prompt can name, typed at a word's start. */
type Trigger = "/" | "$" | "@" | "#";

interface SelectOption {
  readonly label: string;
  readonly description: string;
  readonly value: string;
  readonly disabled?: boolean;
  /** Whether it is part of the choice, in a picker that takes several. */
  readonly checked?: boolean;
  /** The whole text, shown wrapped under the list while this option is highlighted. */
  readonly detail?: string;
  /** The label is a hyperlink (OSC 8) to this address: the terminal opens it on Ctrl-click. */
  readonly href?: string;
  /** Does something else than pick from the list: a search finds it by its label only, last. */
  readonly command?: boolean;
}

interface Picker {
  /** The first line of the highlighted option's detail in view. */
  readonly detailFrom?: number;
  /** A "choice" picker's asker, which gets the chosen option's value. */
  readonly request?: PickRequest;
  readonly query?: string;
  readonly kind: TuiSelectKind;
  readonly title: string;
  readonly status: TuiSelectState["status"];
  readonly options: ReadonlyArray<SelectOption>;
  readonly index: number;
}

/** A choice another controller puts in the picker (`Composer.pick`). */
export interface PickRequest {
  readonly title: string;
  /** "ready" with options and "empty" without, unless given (a list still loading). */
  readonly status?: TuiSelectState["status"];
  readonly options: ReadonlyArray<
    Omit<SelectOption, "description"> & { readonly description?: string }
  >;
  /** What Enter and Esc do, for the hint ("apply" and "cancel" unless given). */
  readonly verbs?: { readonly enter: string; readonly escape: string };
  /** The option the cursor starts on (the first that can be chosen unless given). */
  readonly index?: number;
  /** Runs once it is off the screen: chosen from, left, or with another in its place. */
  readonly onClose?: () => void;
  /** Runs with the chosen option's value after the picker closed. */
  readonly onChoose: (value: string) => void;
  /** The mode that has the keys while it is open ("select" unless given). */
  readonly mode?: TuiMode;
  /** The mode the keys go back to when it closes ("compose" unless given). */
  readonly returnMode?: TuiMode;
  /** A search field above the options: typing narrows them by label and description. */
  readonly searchable?: boolean;
  /**
   * A search that is prose, not a pick: the menu closes and the query stays in
   * the draft after its trigger character, as typed.
   */
  readonly leaves?: (query: string) => boolean;
  /** What the list reads when a search leaves nothing ("nothing to choose" unless given). */
  readonly noMatchText?: string;
  /**
   * Told each search as typed, for a list that holds only part of what can be found: the
   * asker adds the rest with the menu's `PickUpdate`.
   */
  readonly onSearch?: (query: string) => void;
  /** The asker lists what each search finds itself, in `onSearch`: nothing is narrowed here. */
  readonly listsOwn?: boolean;
  /** What the list reads with nothing in it, searched or not. */
  readonly emptyText?: string;
  /** Each option's value is a project, which can be pinned from its row. */
  readonly projects?: boolean;
  /** Listed last while the search field is empty, and never found by a search. */
  readonly trailing?: PickRequest["options"][number];
}

/** Replaces an open picker's status and options (`Composer.pick`). */
export type PickUpdate = (
  next: Pick<PickRequest, "status" | "options" | "emptyText"> & { readonly title?: string },
) => void;

let citationSeq = 0;
const nextCitationId = () => `citation-${(citationSeq += 1)}`;

/** Percent of an allowance left at which a limit above the composer warns. */
const NEARLY_SPENT = 10;
const BAR_HEIGHTS = "▁▂▃▄▅▆▇█";
/** `count` bars rising to full height, one cell each. */
const barGlyphs = (count: number) =>
  Array.from(
    { length: count },
    (_, at) => BAR_HEIGHTS[Math.ceil(((at + 1) * BAR_HEIGHTS.length) / count) - 1]!,
  ).join("");
// The project-scope picker's "All projects" value.
const ALL_PROJECTS = "__all__";
/** Between the projects of one line of the filter; no id holds a line break. */
const SCOPE_IDS = "\n";
const NEW_TARGET = "new";
// The new thread's project picker's last option.
const ADD_PROJECT = "__add-project__";

/** Before a thread's id in the "@" menu: no file's mention and no model's starts so. */
const THREAD_VALUE = "thread:";
/** How many threads one "@" search lists. */
const MOST_THREADS = 20;

const threadTarget = (threadId: string) => `thread:${threadId}`;

const selectionKey = (selection: Selection | null) =>
  selection ? `${selection.kind}:${selection.id}` : "none";

const field = (payload: unknown, name: string): unknown =>
  typeof payload === "object" && payload !== null
    ? (payload as Record<string, unknown>)[name]
    : undefined;

const errorText = (error: unknown) => (error instanceof Error ? error.message : String(error));

const envMode = (mode: ThreadEnvMode | null | undefined): "local" | "worktree" | null =>
  mode === "worktree" ? "worktree" : mode === "local" ? "local" : null;

export interface Composer {
  /** Handle a `composer.*`, `select.*`, `thread.new` or `newThread.*` action. */
  readonly dispatch: (action: string, payload?: unknown) => boolean;
  /** Close the picker while it holds another controller's choice (with this title, if given). */
  readonly closeMenu: (title?: string) => void;
  /**
   * Resolves once this client's own changes on the thread (mode changes, model pick
   * saves) are answered: a turn started another way (a question's answer) runs on them.
   */
  readonly ownChangesSettled: (threadId: string) => Promise<void>;
  /** Attach a context record to the open thread's prompt; false without a thread to reply to. */
  readonly addContext: (record: KnownComposerContextRecord) => boolean;
  /** Quote a part of a reply in the open thread's next message; false without a thread. */
  readonly addCitation: (citation: AssistantCitation) => boolean;
  /** What the open thread's prompt quotes. */
  readonly citations: () => ReadonlyArray<DraftCitation>;
  /** Set (or with "" clear) the comment on a quote. */
  readonly commentCitation: (id: string, comment: string) => void;
  /** The open new-thread draft's id and project, for the sidebar row and the page. */
  readonly draft: () => {
    readonly draftId: string;
    readonly projectId: string | null;
    /** The draft holds text or an image (an empty one is not listed in the sidebar). */
    readonly hasContent: boolean;
    /** Set while it is being sent: the thread it becomes. */
    readonly threadId: string | null;
  } | null;
  /** The new-thread drafts that are not the open one, for their sidebar rows. */
  readonly waitingDrafts: () => ReadonlyArray<{
    readonly draftId: string;
    /** Null once the project is gone. */
    readonly projectId: string | null;
    /** Its first line. */
    readonly label: string;
  }>;
  /**
   * Add text and context to the end of a thread's draft. While a queued message
   * of that thread is edited, they join the draft once the edit ends.
   */
  readonly giveBack: (
    threadId: string,
    text: string,
    records: ReadonlyArray<KnownComposerContextRecord>,
    files?: ReadonlyArray<DraftFile>,
  ) => void;
  /** Files on their way to the MC. */
  readonly uploads: Pick<
    Uploads,
    "attachments" | "status" | "retry" | "connectionLost" | "connectionBack"
  >;
  /** The messages sent to a thread that have not started there yet, in order. */
  readonly outgoing: (threadId: string) => ReadonlyArray<OutgoingRow>;
  /** The MC refuses to resume a stopped turn this provider took, and asks for a message. */
  readonly cannotResume: (instanceId: string) => boolean;
  /** The thread's next message goes to another provider instance than its latest run did. */
  readonly handsOff: (detail: RunsOn & Pick<TuiThreadExtras, "ranOnInstance">) => boolean;
  /** What the provider of this instance is called; undefined for one this client does not know. */
  readonly agentName: (instanceId: string | null) => string | undefined;
  /** What the user calls this account; null when its provider has no other to tell it from. */
  readonly accountName: (instanceId: string) => string | null;
  /** The model a message's reference (`model:claude/opus`) names, by icon and name; null for none. */
  readonly modelLabel: (reference: string) => string | null;
  /** An answer reads other than `before`: a "$" just typed there offers the skills. */
  readonly answerTyped: (before: string, answer: AnswerField) => void;
  /** Whether the provider the next turn runs on has the skill, in the folder it works in. */
  readonly offersSkill: (name: string) => boolean;
  /** What "Edit from here" asks of the composer. */
  readonly rewind: {
    /** The thread's provider cannot forget what came after the rewind point. */
    readonly forgetsHistory: (instanceId: string | undefined) => boolean;
    /** An image is still being read or decoded into a prompt. */
    readonly pending: () => boolean;
    /** The images the thread's prompt holds. */
    readonly attachments: (threadId: string) => number;
    /** Add a rewound message's prompt (after what the prompt holds) and images to the thread's draft. */
    readonly restore: (
      threadId: string,
      prompt: string,
      images: ReadonlyArray<{
        readonly name: string;
        readonly mimeType: string;
        readonly bytes: Uint8Array;
      }>,
    ) => Promise<void>;
  };
  /** The drafts, for the composer that takes over when the client comes back here. */
  readonly kept: () => KeptDrafts;
  /** A message or a new thread is on its way to the environment. */
  readonly sending: () => boolean;
  /** One that `kept` cannot carry on with: the user stays until it is answered. */
  readonly mustAnswer: () => boolean;
  /** The thread was deleted: drops its draft and what waits to be sent there, with their files. */
  readonly forgetThread: (threadId: string) => void;
  /** Re-derive after a store change (selection, detail, shell). */
  readonly sync: () => void;
  /** Re-derive after a layout change (compact footer). */
  readonly relayout: () => void;
  /**
   * The composer's rows besides the editor, for the layout's row split. A
   * one-line prompt (rename, commit, filter) drops the question, the
   * attachments and the compact footer; a popover drops the question.
   */
  readonly chromeRows: (overlay: {
    readonly oneLine: boolean;
    readonly popover: boolean;
  }) => number;
  /** The rows an open picker asks for above the prompt (ChatView's pickerWanted). */
  readonly pickerRows: () => number;
  /**
   * Ask the user to choose in the picker. The returned function replaces the
   * status and options (a list that was loading, or one that changed) while
   * that picker is still open, keeping its search and the option under the cursor.
   */
  readonly pick: (request: PickRequest) => PickUpdate;
  /** Resolves when every request the composer started has settled. */
  readonly idle: () => Promise<void>;
  /** For the palette: what the composer can offer right now. */
  readonly context: () => {
    readonly newDraft: boolean;
    /** A new-thread draft that is not the open one holds something. */
    readonly waitingDraft: boolean;
    readonly page: boolean;
    readonly workspaceMode: NewThreadWorkspaceMode | null;
    readonly threadId: string | null;
    /** The open thread has a turn running (a message can wait behind it). */
    readonly running: boolean;
    readonly stoppable: boolean;
    /** A queued message is open for editing in the prompt. */
    readonly editingQueued: boolean;
    readonly interactionMode: ProviderInteractionMode;
    readonly attachmentCount: number;
    /** Those of them that did not reach the MC. */
    readonly failedUploads: number;
    /** The open thread's last message that still waits for its files can be taken back. */
    readonly canTakeBack: boolean;
    readonly referenceCount: number;
    /** The default the shown fallback notice is about, by name. */
    readonly fallbackFor: string | null;
    /** The next message starts a fresh session. */
    readonly startsFresh: boolean;
    /** What the compact chip switches to; null without one. */
    readonly compactChoice: string | null;
    readonly goal: GoalControls;
  };
}

/** A message on its way, as the conversation shows it. */
export interface OutgoingRow {
  readonly id: string;
  readonly text: string;
  /** What it waits for. */
  readonly note: string;
  readonly canTakeBack: boolean;
  /** What is sent with it, for the message to show meanwhile. */
  readonly attachments: ReadonlyArray<SentAttachment>;
}

/** The thread's model changed elsewhere before a message arrived; the text says to what. */
class SelectionMoved extends Error {}

const OFFLINE_REASON = "not connected to the environment";
/** How long a folder's skills and commands, once read, are offered before being read again. */
const FOLDER_REREAD_MS = 5 * 60_000;
/** How long after a failed read of a folder it is asked for again. */
const FOLDER_RETRY_MS = 30_000;

const hasFolder = (provider: ServerProvider, cwd: string) =>
  provider.workspaceSnapshots?.some((snapshot) => snapshot.cwd === cwd) ?? false;

/**
 * The provider as a thread working in `cwd` sees it: that folder's snapshot's
 * skills and commands first, then the entry's own, one per name. Most
 * providers' skills are a folder's own (Claude's and Codex's entries carry
 * none), read by the MC when a composer asks for that folder.
 */
export const providerInFolder = (provider: ServerProvider, cwd: string): ServerProvider => {
  const snapshot = provider.workspaceSnapshots?.find((candidate) => candidate.cwd === cwd);
  if (!snapshot) return provider;
  const byName = <T extends { readonly name: string }>(
    first: ReadonlyArray<T>,
    then: ReadonlyArray<T>,
  ) => {
    const seen = new Set(first.map((entry) => entry.name));
    return [...first, ...then.filter((entry) => !seen.has(entry.name))];
  };
  return {
    ...provider,
    skills: byName(snapshot.skills, provider.skills ?? []),
    slashCommands: byName(snapshot.slashCommands, provider.slashCommands ?? []),
  };
};

/** A project row, with the new-thread defaults its MC resolves (absent from older MCs). */
type ProjectRow = NonNullable<Parameters<typeof resolveProjectSettings>[2]> & {
  readonly newThreadModelSelection?: ModelSelection | null | undefined;
  readonly newThreadFallback?:
    | { readonly defaultModelSelection: ModelSelection; readonly resetsAt: string | null }
    | undefined;
  readonly newThreadRuntimeMode?: RuntimeMode | undefined;
  readonly machineId?: string | undefined;
};

/** A thread's id, as the client's thread calls take it. */
type ThreadKey = OrchestrationThread["id"];

/** What a thread runs on. */
type RunsOn = Pick<
  OrchestrationThread,
  "id" | "projectId" | "modelSelection" | "interactionMode" | "selectionRevision"
>;

/** A message or a resume not taken by the MC yet, with what was shown when the user asked. */
interface HeldSend {
  readonly threadId: ThreadKey;
  readonly by: "send" | "resume";
  /** The user's own pick, if any: only that rides on the message. */
  pick: ThreadPick | undefined;
  /** What the thread ran on then. */
  readonly model: ModelSelection;
  /** The mode shown then, which the message names: a switch made since is for the next. */
  readonly mode: ProviderInteractionMode;
  /** The revision the thread showed then, on an MC that keeps them. */
  readonly revision: number | undefined;
  /**
   * What the MC was asked, from the first time on. It may have the message though its answer
   * was lost, so asked again it is given the same command, whatever has changed since.
   */
  asked?: Parameters<TuiClient["sendReply"]>;
}

/** What a message to a thread is sent to: the thread as it was at Enter. */
type ReplyTo = RunsOn &
  Pick<OrchestrationThread, "runtimeMode"> &
  Partial<Pick<OrchestrationThread, "messages">>;

type HistoryChoice = "compact" | "keep";

/** A reply after Enter, with all it takes to send it, to ask again and to give it back. */
interface SentReply {
  readonly kind: "reply";
  readonly ids: TuiSendIds;
  readonly to: ReplyTo & Pick<OrchestrationThread, "title">;
  readonly key: string;
  readonly content: DraftContent;
  readonly held: HeldSend;
  /** Approvals are declined for it first; it then steers the turn that waited on them. */
  readonly declines: boolean;
  readonly dispatchMode: "queue" | undefined;
  /** It starts a fresh session ("/clear"). */
  readonly startsOver: boolean;
  /** What the user chose of the compaction they were offered before it; null for no offer. */
  readonly history: HistoryChoice | null;
}

/** A new thread's first message with files, after Enter. */
interface SentThread {
  readonly kind: "thread";
  readonly ids: TuiSendIds;
  readonly draft: NewDraft;
  readonly content: DraftContent;
  readonly input: Omit<TuiCreateThreadInput, "attachments">;
  /** The MC was asked for the thread, and may have made it. */
  asked: boolean;
}

/** A message whose answer never came, with its files as they were uploaded for it. */
export interface UnsettledSend {
  readonly sent: SentReply | SentThread;
  readonly uploads: ReadonlyMap<string, OutboxUpload>;
  /** The machine that was asked, when it is not this environment. */
  readonly machine: string | null;
}

export function createComposer(options: ComposerOptions): Composer {
  const { client, store, state } = options;
  const palette = options.palette ?? THEME;
  const keyName = options.keyName ?? DEFAULT_KEY_NAMES;
  const threadKeys = () => keyPair(keyName("thread.previous"), keyName("thread.next"));
  const newThreadKey = () => {
    const key = keyName("thread.new");
    return key === null ? "" : ` (${key})`;
  };
  /** What leads the caption of a prompt without the keys: the key that brings them back. */
  const promptKey = () => {
    const key =
      options.mode() === "terminal"
        ? keyName("terminal.focus.toggle", "terminal")
        : keyName("composer.focus", "global");
    return key === null ? "" : `${key} prompt · `;
  };
  const decode = options.decodeImage;

  const drafts = new Map<string, Draft>(options.kept?.drafts);
  const interactionOverrides = new Map<string, ProviderInteractionMode>();
  /** The model picked on each started thread, until the thread moves past it (`nextPick`). */
  const modelOverrides = new Map<string, ThreadPick>();
  /** This client's own mode changes on each thread that may still move its revision on. */
  const ownChanges = new Map<string, OwnSelectionChange[]>();
  const pickHere = (
    detail: Pick<OrchestrationThread, "id" | "selectionRevision">,
    selection: ModelSelection,
  ): ThreadPick => pickOn(detail, selection, ownChanges.get(detail.id) ?? []);
  const ownModePending = (threadId: string) =>
    (ownChanges.get(threadId) ?? []).some((change) => change.outcome === "pending");
  /**
   * A mode change of this client's own moves the thread's revision on without
   * replacing the pick; its reply says to which revision (`nextPick`).
   */
  const ownModeSent = (
    detail: Pick<OrchestrationThread, "id" | "selectionRevision">,
  ): OwnSelectionChange => {
    const change: OwnSelectionChange = {
      sentAt: detail.selectionRevision ?? null,
      outcome: "pending",
    };
    ownChanges.set(detail.id, [...(ownChanges.get(detail.id) ?? []), change]);
    const pick = modelOverrides.get(detail.id);
    if (pick) modelOverrides.set(detail.id, { ...pick, own: [...pick.own, change] });
    for (const send of heldFor(detail.id))
      if (send.pick) send.pick = { ...send.pick, own: [...send.pick.own, change] };
    return change;
  };
  /**
   * The sends that wait: for their thread's own changes, their files or those before them.
   * A resume is one of them, and alone in its thread: it is not pressed past a message
   * (`resumeLimited`), nor is a message sent past it (`resumeUnderWay`).
   * A held pick follows the own changes as the thread's override does, so it goes against
   * the revision their replies moved the thread to; a pick made meanwhile is saved once
   * the send goes (`savePick`), for the next turn.
   */
  const heldSends = new Set<HeldSend>();
  const heldFor = (threadId: ThreadKey) =>
    [...heldSends].filter((send) => send.threadId === threadId);
  /**
   * The MC answered: the revision the change moved the thread to, or none when it
   * moved nothing or was refused (`null`). An MC that keeps revisions names one in
   * every reply that moved the thread, and one that keeps none never counts the
   * change (`nextPick`), so each thread's own MC decides, wherever it runs.
   */
  const ownModeAnswered = (
    threadId: ThreadKey,
    change: OwnSelectionChange,
    revision: number | undefined | null,
  ) => {
    change.outcome = revision ?? "none";
    settlePick(selectedDetail());
    savePick(threadId);
    if (!ownModePending(threadId)) {
      const waiting = ownSettledWaiters.get(threadId) ?? [];
      ownSettledWaiters.delete(threadId);
      for (const resolve of waiting) resolve();
    }
    publish();
  };
  /** Threads whose latest pick waits to be saved until their own changes are answered. */
  const unsavedPicks = new Set<ThreadKey>();
  /** Sends waiting for each thread's own changes to be answered (`ownChangesSettled`). */
  const ownSettledWaiters = new Map<ThreadKey, Array<() => void>>();
  /**
   * Resolves once none of this client's own changes on the thread (mode changes and
   * pick saves, the ones their answers set off included) is unanswered. Each reply,
   * refusals and failures too, settles its change, so the wait ends with them.
   */
  const ownChangesSettled = (threadId: ThreadKey): Promise<void> => {
    if (!ownModePending(threadId)) return Promise.resolve();
    const { promise, resolve } = Promise.withResolvers<void>();
    ownSettledWaiters.set(threadId, [...(ownSettledWaiters.get(threadId) ?? []), resolve]);
    return promise;
  };
  /**
   * The user's model pick on an existing thread: held for the next send, and on an MC
   * that keeps selection revisions saved at once (`thread.model-selection.set` against
   * the revision it was picked on), so a turn that starts any other way runs on it.
   * The save is an own change like a mode change, so its revision is accounted for. An
   * MC without revisions takes the pick at send instead.
   */
  const pickOnThread = (detail: OrchestrationThread, selection: ModelSelection) => {
    modelOverrides.set(detail.id, pickHere(detail, selection));
    if (detail.selectionRevision === undefined) return;
    unsavedPicks.add(detail.id);
    savePick(detail.id);
  };
  /**
   * Whether a stale refusal says the thread runs the pick held by now, whichever command
   * was refused (another client chose it too, or an earlier send carried it). The pick
   * then stays, from the revision the refusal names, as does a waiting send's; one made
   * on a later row stands on its own. Call it before the refused change is answered
   * (`ownModeAnswered`), which reads the row and would count the changes made elsewhere
   * against the pick.
   */
  const standOnRefusal = (threadId: ThreadKey, stale: SelectionStale): boolean => {
    const runs = stale.modelSelection;
    const at = stale.selectionRevision;
    const isRun = (pick: ThreadPick) => runs !== null && modelSelectionsEqual(pick.selection, runs);
    const stood = (pick: ThreadPick) =>
      at !== null && pick.base !== null && at >= pick.base ? standAt(pick, at) : pick;
    for (const send of heldFor(threadId))
      if (send.pick && isRun(send.pick)) send.pick = stood(send.pick);
    const pick = modelOverrides.get(threadId);
    if (!pick || !isRun(pick)) return false;
    modelOverrides.set(threadId, stood(pick));
    return true;
  };
  /**
   * Saves the thread's latest pick once none of this client's own changes is on its
   * way, against the revision their replies moved the thread to (`standingBase`):
   * picks made in quick succession (an effort key held down) are coalesced into one
   * save, and never refused for each other. A stale refusal is another client's change.
   */
  const savePick = (threadId: ThreadKey) => {
    if (!unsavedPicks.has(threadId) || ownModePending(threadId)) return;
    // A pick made after a send was submitted must not move the revision under it.
    const picked = modelOverrides.get(threadId)?.selection;
    if (heldFor(threadId).some((send) => send.pick?.selection !== picked)) return;
    unsavedPicks.delete(threadId);
    const pick = modelOverrides.get(threadId);
    const base = pick ? standingBase(pick) : null;
    if (!pick || base === null) return;
    const change = ownModeSent({ id: threadId, selectionRevision: base });
    void track(
      client.setThreadModel(threadId, pick.selection, base).then(
        (revision) => ownModeAnswered(threadId, change, revision),
        (error) => {
          const stale = selectionStaleRefusal(error);
          // A newer pick waiting to be saved speaks for itself once it is.
          const current = modelOverrides.get(threadId)?.selection === pick.selection;
          // A thread already on the pick held by now refused nothing the user still wants.
          const stands = stale !== null && standOnRefusal(threadId, stale);
          // Any other failure keeps the pick: the send still carries it.
          if (stale && current && !stands) {
            modelOverrides.delete(threadId);
            const now = stale.modelSelection ?? selectedDetail()?.modelSelection ?? null;
            store.setStatus(
              now
                ? `This thread moved to ${modelButtonLabel(now)} on ${providerLabel(now)} elsewhere. Pick again.`
                : "This thread's model changed elsewhere. Pick again.",
              "warning",
            );
          } else if (!stale) {
            store.setStatus(
              `model change failed: ${error instanceof Error ? error.message : String(error)}`,
              "error",
            );
          }
          ownModeAnswered(threadId, change, null);
        },
      ),
    );
  };
  /**
   * A pick gives way once the thread moves past it, its own send being taken
   * included, so a later change made on another client shows (upstream #20886).
   */
  const settlePick = (detail: OrchestrationThread | null) => {
    if (!detail) return;
    const revision = detail.selectionRevision;
    const own = (ownChanges.get(detail.id) ?? []).filter(
      (change) =>
        change.outcome === "pending" ||
        (revision !== undefined && ownChangeAhead(change, revision)),
    );
    if (own.length > 0) ownChanges.set(detail.id, own);
    else ownChanges.delete(detail.id);
    // One the thread moved past elsewhere goes as it was, for the MC to refuse the send.
    for (const send of heldFor(detail.id))
      if (send.pick) send.pick = nextPick(modelOptions, send.pick, detail) ?? send.pick;
    const pick = modelOverrides.get(detail.id);
    if (!pick) return;
    const next = nextPick(modelOptions, pick, detail);
    if (next === null) modelOverrides.delete(detail.id);
    else if (next !== pick) modelOverrides.set(detail.id, next);
  };
  /** What the user chose on a page's prompt, by its key: an ask runs with it. */
  const pageChoices = new Map<
    string,
    {
      readonly projectId?: string;
      readonly modelSelection?: ModelSelection;
      readonly runtimeMode?: RuntimeMode;
      readonly interactionMode?: ProviderInteractionMode;
    }
  >();
  /** The model last sent with, per provider instance, newest last (this session). */
  const lastUsedModels = new Map<string, ModelSelection>();
  /** The options last given to each account's model (`instance\nmodel`), this session. */
  const keptOptions = new Map<string, NonNullable<ModelSelection["options"]>>();
  const keepOptions = (selection: ModelSelection) => {
    if (selection.options)
      keptOptions.set(`${selection.instanceId}\n${selection.model}`, selection.options);
  };
  const keptFor = (instanceId: string, model: string) => keptOptions.get(`${instanceId}\n${model}`);
  const rememberModel = (selection: ModelSelection | null | undefined) => {
    if (!selection) return;
    keepOptions(selection);
    lastUsedModels.delete(selection.instanceId);
    lastUsedModels.set(selection.instanceId, selection);
  };
  /** The models the environment's own providers offer. */
  let listedModels: ReadonlyArray<ModelOption> = [];
  /** Those, and the ones of a provider that only some project has on. */
  let modelOptions: ReadonlyArray<ModelOption> = [];
  let settings: ServerSettings = DEFAULT_SERVER_SETTINGS;
  // Every configured provider (signed out and disabled ones too), for the composer's notice.
  let providers: ReadonlyArray<ServerProvider> = [];
  /** The MC has pushed its providers: they are newer than any `listModels` or config read. */
  let providersPushed = false;
  /** Whether the MC checks for new models alone; an older one would read every provider again. */
  let catalogRefresh = false;
  /** The provider switches of projects on other machines, as those last said (`askProviders`). */
  const switchesThere = new Map<string, ProviderSwitches>();
  const isElsewhere = (project: ProjectRow) =>
    project.machineId !== undefined &&
    project.machineId !== store.getState().shell?.machines?.[0]?.id;
  const switchesIn = (projectId: string | null): ProviderSwitches => {
    if (projectId === null) return {};
    const project = projects().find((candidate) => candidate.id === projectId);
    return project && isElsewhere(project)
      ? (switchesThere.get(projectId) ?? {})
      : providerSwitches(settings, projectId);
  };
  /** The providers as they stand for a project, its own switches applied. */
  const providersIn = (projectId: string | null) =>
    providersInProject(providers, switchesIn(projectId));
  /** The models the prompt's project can be given. */
  const offeredModels = () =>
    modelsInProject(listedModels, providers, switchesIn(promptProjectId()));
  /** Lists the models again after the providers or a project's switches changed. */
  const relistModels = () => {
    const own = Object.keys(settings.projectSettingsOverrides ?? {}).map((id) =>
      providerSwitches(settings, id),
    );
    const on = [...own, ...switchesThere.values()].flatMap((switches) =>
      Object.entries(switches).filter(([, enabled]) => enabled),
    );
    modelOptions = modelsInProject(listedModels, providers, Object.fromEntries(on));
  };
  let named = {
    options: modelOptions,
    providers,
    byToken: new Map<string, ModelMention>() as ReadonlyMap<string, ModelMention>,
  };
  /**
   * Each instance and folder whose own skills and commands were asked for:
   * whether the read is still out, whether the MC kept what it read, and
   * until when the answer stands.
   */
  const foldersAsked = new Map<
    string,
    { readonly reading: boolean; readonly kept: boolean; readonly stands: number }
  >();
  /** The accounts the MC's usage hubs report, as its config last said. */
  let usageSources: UsageLimitSourceSnapshots = [];
  const readConfig = (config: Awaited<ReturnType<typeof client.getServerConfig>>) => {
    settings = config.settings;
    if (!providersPushed) providers = config.providers ?? [];
    usageSources = config.usageLimitSources ?? [];
    catalogRefresh = config.environment?.capabilities?.modelCatalogRefresh === true;
  };
  /** "/usage-limits" was asked in this thread: the driver whose limits show above the prompt. */
  let limitsShown: { readonly key: string; readonly driver: ServerProvider["driver"] } | null =
    null;
  let stopLimits: (() => void) | null = null;
  const closeLimits = () => {
    stopLimits?.();
    stopLimits = null;
    limitsShown = null;
  };
  /** Threads whose next message starts a fresh session. */
  const fresh = new Set<string>();
  /** Whether the prompt is a thread's whose MC can start one. */
  const canStartFresh = (): boolean => {
    const selection = store.getState().selection;
    return (
      !newDraft &&
      !openPage() &&
      selection?.kind === "thread" &&
      options.startsFresh?.(selection.id) === true
    );
  };
  /**
   * What the draft asks in a side chat; null when it is an ordinary message. On an MC that has no
   * side chats the command is the provider's where it has one of the name, else it is refused.
   */
  const askedBeside = (draft: Draft): string | null => {
    const { selection } = store.getState();
    if (newDraft || openPage() || draft.editing || selection?.kind !== "thread") return null;
    const question = options.sideChats ? sideQuestion(draft.text) : null;
    if (question === null || options.sideChats?.has(selection.id) === true) return question;
    const name = /^\/(\S+)/.exec(draft.text.trim())?.[1]?.toLowerCase();
    const active = activeProvider();
    const own = active ? providerInFolder(active, skillsCwd()).slashCommands : [];
    return own?.some((command) => command.name.toLowerCase() === name) ? null : question;
  };
  const startsFresh = (key: string | null) => key !== null && fresh.has(key) && canStartFresh();
  /** Threads whose next message goes with the full history, though compacting is offered. */
  const keepsHistory = new Set<string>();
  /** What compacting a long idle thread before the prompt's message would summarise, or null. */
  const compactChip = (): number | null => {
    const detail = newDraft || openPage() ? null : selectedDetail();
    const key = target();
    if (!detail || key === null || startsFresh(key) || draftFor(key).editing || isWorking(detail))
      return null;
    return offeredCompaction(rowOf(detail.id)?.compactOffer, activeProvider(), nowMs());
  };
  const toggleCompactFirst = () => {
    const key = target();
    if (key === null || compactChip() === null) {
      store.setStatus("There is nothing to compact before this message.", "info");
      return;
    }
    if (!keepsHistory.delete(key)) keepsHistory.add(key);
    publish();
  };
  /** Answer "/clear": nothing is sent, and the thread's next message starts over. */
  const armFresh = (key: string) => {
    fresh.add(key);
    setDraft(key, (current) => ({ ...current, text: "" }));
    store.setStatus("The next message starts a fresh session.", "info");
    publish();
  };
  const modeCommand = (name: string) =>
    MODE_COMMANDS.find((entry) => entry.name === name.toLowerCase());
  /** Answers "/plan" and "/default": the mode switches, and nothing is sent. */
  const switchMode = (name: string): boolean => {
    const command = modeCommand(name);
    if (!command) return false;
    setDraft(target(), (current) => ({ ...current, text: "" }));
    setInteractionMode(command.mode);
    return true;
  };
  /** Whether there was one to dismiss: the next message goes on in the session as it is. */
  const dismissFresh = (): boolean => {
    const key = target();
    if (key === null || !startsFresh(key)) return false;
    fresh.delete(key);
    store.setStatus("The next message continues the current session.", "info");
    publish();
    return true;
  };
  /** Whether "/<name>" asks in a side chat on the open thread's MC, not in the thread. */
  const offersBeside = (name: string) => {
    const threadId = selectedDetail()?.id;
    return sideCommand(name) && threadId !== undefined && options.sideChats?.has(threadId) === true;
  };
  /**
   * A provider's own commands, with "/usage-limits" where the MC knows its limits. Never its
   * "/clear": that would end a session HAL-C2 still takes to be running.
   */
  const providerCommands = (provider: ServerProvider | undefined) =>
    (
      withUsageLimitsCommands(provider ? [provider] : [], usageSources)[0]?.slashCommands ?? []
    ).filter(({ name }) => name.toLowerCase() !== FRESH_COMMAND.name && !offersBeside(name));
  /** The models a message can name, by what it holds; read again when one of the lists changes. */
  const namedModels = () => {
    if (named.options !== modelOptions || named.providers !== providers) {
      const mentions = modelMentions(modelOptions, providers);
      named = {
        options: modelOptions,
        providers,
        byToken: new Map(mentions.map((mention) => [mention.token, mention])),
      };
    }
    return named.byToken;
  };
  /** The provider behind the model the next turn runs on. */
  const activeProvider = () =>
    providers.find((candidate) => candidate.instanceId === activeModel()?.instanceId);
  /** Answer "/usage-limits": the provider's windows above the prompt, and the command gone from it. */
  const showLimits = (key: string, provider: ServerProvider) => {
    closeLimits();
    limitsShown = { key, driver: provider.driver };
    setDraft(key, (current) => ({ ...current, text: "" }));
    store.setStatus(`${provider.displayName ?? provider.driver} limits.`, "info");
    // Followed while they show, so a window that moves is not left stale.
    stopLimits = client.subscribeUsageLimits((snapshot) => {
      providers = snapshot.providers;
      usageSources = snapshot.sources;
      publish();
    });
    publish();
  };
  const nowMs = () => options.nowMs?.() ?? Date.now();
  /** An account's window in its colour, or the warning's once nearly spent, which it says too. */
  const limitPart = (text: string, member: LimitPoolMember) =>
    remainingPercent(member.window) <= NEARLY_SPENT
      ? chunk(`${text} · nearly spent`, { fg: palette.warning })
      : chunk(text, { fg: readableColour(limitColour(member.account)) ?? palette.dim });
  /** An account by its name; one known only by an email stays unnamed, as it is hidden here. */
  const limitName = ({ displayName }: LimitAccount, at: number) =>
    displayName === null || displayName.includes("@")
      ? `account ${at + 1}`
      : printable(displayName);
  /**
   * The limits of one driver's accounts (this machine's and its hubs'): a row for each window,
   * and one for each account when they are several.
   */
  const limitRows = (driver: ServerProvider["driver"]): StyledText[] => {
    const now = nowMs();
    const shown = new Map([
      [
        "local" as never,
        {
          entry: { target: { label: "This machine" } },
          serverConfig: { providers, usageLimitSources: usageSources },
        },
      ],
    ]);
    const label = providers.find((provider) => provider.driver === driver)?.displayName ?? driver;
    const pool = collectLimitPools(collectLimitAccounts(shown as never), now).find(
      (candidate) => candidate.driver === driver,
    );
    const plain = (text: string) => styled(chunk(text, { fg: palette.dim }));
    const rows = collectLimitNotices(shown as never).map(plain);
    if (!pool) return [...rows, plain(`${label}: no limits reported.`)];
    const several = pool.accounts.length > 1;
    for (const window of pool.windows) {
      const resets = window.members
        .map((member) => formatResetsIn(member.window, now))
        .find(Boolean);
      const left = `${label} ${window.label}: ${window.remainingPercent}% left`;
      rows.push(
        styled(
          several ? chunk(left, { fg: palette.dim }) : limitPart(left, window.members[0]!),
          resets ? chunk(` · ${resets}`, { fg: palette.dim }) : null,
        ),
      );
    }
    if (several)
      pool.accounts.forEach((account, at) => {
        const parts = pool.windows.flatMap((window) =>
          window.members.flatMap((member) =>
            member.account === account
              ? [
                  chunk(" · ", { fg: palette.dim }),
                  limitPart(`${window.label} ${remainingPercent(member.window)}% left`, member),
                ]
              : [],
          ),
        );
        rows.push(styled(chunk(`  ${limitName(account, at)}`, { fg: palette.dim }), ...parts));
      });
    return rows;
  };
  // No draft this composer opens is number 0, so nothing asked for one of them lands here.
  const revived = (draft: NewDraft, draftId: string): NewDraft => ({
    ...draft,
    draftId,
    originKey: null,
    sending: false,
    // The composer that asked is gone, and its answer with it: `resumeNewThread` asks again.
    ...(draft.providersThere !== undefined && { providersThere: "unasked" }),
  });
  let newDraft: NewDraft | null = options.kept?.newDraft
    ? revived(options.kept.newDraft, "draft-0")
    : null;
  let waiting: ReadonlyArray<WaitingDraft> = (options.kept?.waiting ?? []).map(
    ({ draft, content }, at) => ({ draft: revived(draft, `kept-${at}`), content }),
  );
  let picker: Picker | null = null;
  /** The chrome rows by source, so a one-line prompt or a popover can drop some (ChatView). */
  let chromeParts = {
    question: 0,
    attachments: 0,
    compact: 0,
    context: 0,
    notice: 0,
    references: 0,
  };
  /** Set by Ctrl+Up / Ctrl+Down; null follows the text. */
  let rowsOverride: number | null = null;
  let replyPending = false;
  /** The draft whose send `replyPending` waits on. */
  let replyKey: string | null = null;
  /** Why the last send to a thread was refused, by draft key, until it is sent again. */
  const sendFailures = new Map<string, string>();
  /** Why the last Resume of a thread failed, by draft key, until the thread moves on from the run. */
  const resumeRefusals = new Map<string, { readonly runId: string; readonly reason: string }>();
  const resumeRefusal = (key: string, detail: OrchestrationThread | null) => {
    const refused = resumeRefusals.get(key);
    if (!refused || !detail) return undefined;
    const stopped = (detail as TuiThreadExtras).resumableRunId ?? limitedRun(rowOf(detail.id));
    return stopped === refused.runId ? refused.reason : undefined;
  };
  /** The limited run each thread was last resumed from: resumed once, unless that failed. */
  const resumedLimits = new Map<string, string>();
  /** The last mode change on each thread that failed, so a resume waiting on one knows. */
  const failedModes = new Map<string, { readonly reason: string }>();
  const sendingDraft = () => newDraft?.sending === true;
  /**
   * The threads being made without files, a draft closed meanwhile included: under no ids of
   * their own, they cannot be asked for again.
   */
  let creating = 0;
  let switchPending = false;
  let draftCount = 0;
  let switchToken = 0;
  /** The images being read, each by the draft it is for. */
  const imageLoads = new Set<{ readonly key: string }>();
  /** Which load an attached image came from: a draft lists them as they were added. */
  const loadOrder = new WeakMap<ComposerImageAttachment, number>();
  let loadCount = 0;
  let clipboardSequence = 0;
  const inflight = new Set<Promise<unknown>>();

  const track = <T>(promise: Promise<T>): Promise<T> => {
    inflight.add(promise);
    void promise.finally(() => inflight.delete(promise)).catch(() => {});
    return promise;
  };

  /** Edited queued messages being saved: their files stay until the MC has answered. */
  const savingEdits = new Set<DraftContent>();
  /** Asks from pages on their way: they name their files, whatever the draft holds by now. */
  const asking = new Set<{ readonly content: DraftContent; readonly place: string }>();
  /** Every file still wanted, and the machine whose MC is to have it (null: not known yet). */
  const heldFiles = () => {
    const held: Array<{ file: DraftFile; place: string | null }> = [];
    const hold = (content: DraftContent | null | undefined, place: string | null) => {
      for (const file of content?.files ?? []) held.push({ file, place });
    };
    const project = newDraft ? newProject() : null;
    const page = openPage();
    if (page) pagePlaces.set(page.key, pagePlace(page));
    for (const [key, draft] of drafts) {
      const place =
        key === NEW_TARGET
          ? project && machineOf(project)
          : key.startsWith(threadTarget(""))
            ? (threadMachine(key.slice(threadTarget("").length)) ?? "")
            : (pagePlaces.get(key) ?? null);
      hold(draft, place);
      hold(draft.editing?.stashed, place);
      hold(draft.editing?.returned, place);
    }
    for (const { draft, content } of waiting) {
      const itsProject = projects().find(({ id }) => id === draft.projectId);
      hold(content, itsProject ? machineOf(itsProject) : null);
    }
    for (const edit of savingEdits) hold(edit, null);
    for (const { content, place } of asking) hold(content, place);
    // A message that waits goes to the machine its thread is on by then.
    for (const { lane, content } of uploads.outgoing())
      hold(content, sentThread(lane) ? null : (threadMachine(lane) ?? ""));
    for (const { file, threadId } of options.answers?.files() ?? [])
      if (!deleted.has(threadTarget(threadId)))
        held.push({ file, place: threadMachine(threadId) ?? "" });
    return held;
  };
  // Where the files of each page's draft go: a page that is not open says nothing of itself.
  const pagePlaces = new Map<string, string>();
  const pagePlace = (page: ComposerPage) => page.machineId ?? threadMachine("") ?? "";
  const uploads = createUploads({
    client,
    online: !options.offline?.(),
    open: options.openLocalFile ?? (() => Promise.reject(new Error("no file reader"))),
    held: heldFiles,
    track: (work) => void track(work),
    changed: () => {
      publish();
      options.onUploads?.();
    },
  });

  // ── Derived context ──────────────────────────────────────────────────────

  const projects = () => store.getState().shell?.projects ?? [];
  const rowOf = (threadId: string) =>
    store.getState().shell?.threads.find((thread) => thread.id === threadId);
  /** The machine of the selected thread while it is away; null when it can be reached. */
  const awayMachine = (): string | null => {
    const { selection } = store.getState();
    const row = selection?.kind === "thread" ? rowOf(selection.id) : undefined;
    return row?.offline ? printable(row.machine ?? "Its machine") : null;
  };
  const selectedDetail = (): OrchestrationThread | null => {
    const current = store.getState();
    const selection = current.selection;
    if (selection?.kind !== "thread") return null;
    return current.detail && current.detail.id === selection.id ? current.detail : null;
  };
  /** The open Space page, unless a new-thread draft has the prompt. */
  const openPage = (): ComposerPage | null => (newDraft ? null : (options.page?.() ?? null));
  /** Whether a message's lane is a new thread's, by its draft. */
  const sentThread = (lane: string) => lane.startsWith(`${NEW_TARGET}:`);
  const target = (): string | null => {
    if (newDraft) return NEW_TARGET;
    const page = openPage();
    if (page) return page.key;
    const selection = store.getState().selection;
    return selection?.kind === "thread" ? threadTarget(selection.id) : null;
  };
  const draftFor = (key: string | null): Draft =>
    key ? (drafts.get(key) ?? EMPTY_DRAFT) : EMPTY_DRAFT;
  const isBlank = (draft: Draft) =>
    draft.text.length === 0 &&
    attachmentCount(draft) === 0 &&
    !draft.contexts?.length &&
    !draft.citations?.length &&
    !draft.editing;
  /** What a draft's text named before it was erased: an undo brings the text back. */
  const erased = new Map<string, Pick<Draft, "references" | "linked">>();
  /** The drafts of threads that are gone: nothing on its way comes back to one. */
  const deleted = new Set<string>();
  const forgetThread = (threadId: string) => {
    const key = threadTarget(threadId);
    deleted.add(key);
    for (const { id, lane } of uploads.outgoing()) if (lane === threadId) uploads.takeBack(id);
    drafts.delete(key);
    erased.delete(key);
    publish();
  };
  const setDraft = (key: string | null, update: (draft: Draft) => Draft) => {
    if (!key || deleted.has(key)) return;
    const had = drafts.has(key);
    const next = update(draftFor(key));
    if (isBlank(next)) {
      if (had) erased.set(key, { references: next.references ?? [], linked: next.linked ?? [] });
      drafts.delete(key);
    } else drafts.set(key, next);
    publish();
    // The new-thread draft's sidebar row follows whether it holds anything.
    if (key === NEW_TARGET && had !== drafts.has(key)) options.onDraftChange?.();
  };
  // Prompt recall: ↑ in an empty prompt walks back through the thread's sent
  // prompts, ↓ walks forward and past the newest clears the prompt. Recall
  // only continues while the prompt still holds the recalled text.
  let recall: { readonly key: string; readonly index: number; readonly text: string } | null = null;
  const recallPrompt = (direction: "previous" | "next"): boolean => {
    const key = target();
    const detail = selectedDetail();
    if (!key || newDraft || openPage() || !detail) return false;
    const current = draftFor(key).text;
    const recalling = recall !== null && recall.key === key && recall.text === current;
    if (!recalling && (direction === "next" || current.length > 0)) return false;
    const sent = detail.messages
      .filter(
        (message) =>
          message.role === "user" && message.text.trim().length > 0 && !sentByOther(message),
      )
      .map((message) => withoutFileLinks(message.text));
    const index = (recalling ? recall!.index : sent.length) + (direction === "previous" ? -1 : 1);
    if (index < 0) return recalling;
    const { text, references } = sent[index] ?? { text: "", references: [] };
    recall = index < sent.length ? { key, index, text } : null;
    setDraft(key, (draft) => ({ ...draft, text, references }));
    return true;
  };
  const threadInteraction = (detail: RunsOn) =>
    interactionOverrides.get(detail.id) ?? detail.interactionMode;
  /**
   * What a turn runs on when the chosen account cannot run one (upstream #23957):
   * a ready account of the same driver that lists the model takes over, with the
   * options last given to the model there, else the ones picked here. Failing
   * that a draft or a page's ask takes the first ready account's default model.
   * A started thread never comes here: it shows what it runs (`threadModel`).
   */
  const runnable = (selection: ModelSelection | null): ModelSelection | null => {
    const accounts = providersIn(promptProjectId());
    const chosen = selection
      ? accounts.find((provider) => provider.instanceId === selection.instanceId)
      : undefined;
    // An account the config has not named (or not yet loaded) is taken at its word.
    if (selection && (!chosen || providerReady(chosen))) return selection;
    const on = (instanceId: ModelSelection["instanceId"], model: string, picked?: ModelSelection) =>
      resolveModelSelection(
        modelOptions,
        createModelSelection(instanceId, model, keptFor(instanceId, model) ?? picked?.options),
      );
    if (selection && chosen) {
      for (const candidate of accounts) {
        if (!providerReady(candidate) || candidate.driver !== chosen.driver) continue;
        if (candidate.instanceId === chosen.instanceId) continue;
        const slug = fallbackModelSlug(candidate, selection.model);
        if (slug !== null) return on(candidate.instanceId, slug, selection);
      }
    }
    for (const candidate of accounts) {
      const slug = providerReady(candidate) ? defaultModelSlug(candidate) : null;
      if (slug !== null) return on(candidate.instanceId, slug);
    }
    return selection;
  };
  /** What a started thread's composer shows: the user's pick, else what it runs, never another account. */
  const threadModel = (detail: RunsOn): ModelSelection | null =>
    modelOverrides.get(detail.id)?.selection ?? ownModel(detail.modelSelection);
  /** A subagent whose agent has not said its effort: the model's default would be a guess. */
  const effortUnreported = (detail: RunsOn): boolean =>
    !modelOverrides.has(detail.id) &&
    isSubagentThread(rowOf(detail.id) ?? {}) &&
    getReasoningEffort(detail.modelSelection) === null;
  /** A thread's selection on its own account, a model saved under an alias ("5.4") named as listed. */
  const ownModel = (selection: ModelSelection | null | undefined): ModelSelection | null => {
    if (!selection) return null;
    const account = providers.find((provider) => provider.instanceId === selection.instanceId);
    const slug = account ? fallbackModelSlug(account, selection.model) : null;
    const listed =
      slug !== null && slug !== selection.model
        ? createModelSelection(selection.instanceId, slug, selection.options)
        : selection;
    return resolveModelSelection(modelOptions, listed) ?? listed;
  };
  /** A provider the next send cannot use takes no handoff, nor does a thread nothing ran on. */
  const handsOff: Composer["handsOff"] = (detail) => {
    const next = threadModel(detail)?.instanceId;
    if (detail.ranOnInstance === undefined || next === detail.ranOnInstance) return false;
    return providersIn(detail.projectId).some(
      (account) => account.instanceId === next && providerReady(account),
    );
  };
  /** Whether the draft's project's machine can run a picked model. */
  const runsThere = (draft: NewDraft, selection: ModelSelection): boolean => {
    if (!Array.isArray(draft.providersThere)) return true;
    const account = (draft.providersThere as ReadonlyArray<ServerProvider>).find(
      (provider) => provider.instanceId === selection.instanceId,
    );
    return (
      !!account && providerReady(account) && fallbackModelSlug(account, selection.model) !== null
    );
  };
  /**
   * The draft's model: the user's pick, else what its project's MC says a new
   * thread there gets, else as in the web client: the project's default (its own,
   * else the environment's), then what the open thread's composer showed, then
   * the model last sent with.
   */
  const newModel = (): ModelSelection | null => {
    if (!newDraft) return null;
    const picked = newDraft.pickedModel;
    const selection =
      (picked && runsThere(newDraft, picked) ? picked : null) ??
      newThreadModel(newDraft.projectId, newProject()) ??
      newDraft.carriedModel ??
      [...lastUsedModels.values()].at(-1) ??
      null;
    return runnable(
      selection ? (resolveModelSelection(modelOptions, selection) ?? selection) : null,
    );
  };
  const draftRuntime = (draft: NewDraft): RuntimeMode =>
    draft.pickedRuntime ?? newThreadRuntime(draft.projectId, newProject());
  /** Only the newest question counts: an earlier one may be answered after it was asked again. */
  let providerAsks = 0;
  const stillAsking = (project: { readonly title: string } | null | undefined) =>
    `Still asking ${project?.title}'s machine what it can run.`;
  /** Asks a cluster member's project which accounts its machine has. */
  const askProviders = (draftId: string, project: ReturnType<typeof projects>[number]) => {
    if (!project.machineId) return;
    const ask = ++providerAsks;
    const answered = (there: NewDraft["providersThere"]) => {
      if (ask !== providerAsks) return;
      if (newDraft?.draftId !== draftId || newDraft.projectId !== project.id) return;
      newDraft = { ...newDraft, providersThere: there };
      if (store.getState().status === stillAsking(project)) store.setStatus("");
      publish();
    };
    void track(
      client.getServerConfig(project.workspaceRoot, project.id).then(
        (config) => {
          const switches = providerSwitches(config.settings, idOnItsMachine(project));
          switchesThere.set(project.id, switches);
          relistModels();
          answered(config.providers && providersInProject(config.providers, switches));
        },
        // The MC refuses an account a machine lacks, but not a model: the thread
        // would be made and its run fail. A pick is not sent until this is known.
        () => answered("unasked"),
      ),
    );
  };
  /** Reads what a project on another machine turned off there; nothing to ask for one here. */
  const askSwitches = async (projectId: string | null): Promise<void> => {
    const project = projects().find((candidate) => candidate.id === projectId);
    if (!project || !isElsewhere(project)) return;
    const machine = store.getState().shell?.machines?.find(({ id }) => id === project.machineId);
    if (machine?.online === false) return;
    await client.getServerConfig(project.workspaceRoot, project.id).then(
      (config) => {
        switchesThere.set(project.id, providerSwitches(config.settings, idOnItsMachine(project)));
        relistModels();
        refreshModelPicker();
      },
      // Unread, the last answer stands: the MC refuses a turn on one that is off.
      () => {},
    );
  };
  // A page's ask runs where the user picked, else where the MC says; on the model a new
  // thread there would start on (openNewThread's order), with that project's defaults.
  const pageProjectId = (page: ComposerPage) =>
    pageChoices.get(page.key)?.projectId ?? page.defaultProjectId;
  const pageProject = (page: ComposerPage) => {
    const id = pageProjectId(page);
    return id === null ? null : (projects().find((project) => project.id === id) ?? null);
  };
  /**
   * The model new threads in a project start on: what the MC that owns the project
   * says, else the project's own, even on an account that is off (`runnable` falls
   * back from it, keeping its options, upstream #23957) but not one the user hid, else
   * the environment's.
   */
  const newThreadModel = (projectId: string | null, project: ProjectRow | null | undefined) => {
    if (project?.newThreadModelSelection) return project.newThreadModelSelection;
    return projectDefaultModel(settings, projectId as never, project);
  };
  /** The access new threads in a project start with: the owning MC's word, else the settings here. */
  const newThreadRuntime = (
    projectId: string | null,
    project: ProjectRow | null | undefined,
    from: ServerSettings = settings,
  ) =>
    project?.newThreadRuntimeMode ??
    resolveProjectSettings(from, projectId as never, project).settings.defaultRuntimeMode;
  /**
   * The owning MC names whether containment is on, its tier, and why it cannot
   * be made. An MC that names nothing never sandboxes; an older one means `os`.
   */
  const sandboxIn = (projectId: string | null) => {
    const state =
      projectId === null
        ? undefined
        : projects().find((project) => project.id === projectId)?.agentSandbox;
    const on = state?.on === true;
    const sandboxTier = on ? (state?.tier ?? "os") : "off";
    return {
      sandboxed: on,
      sandboxReason: on ? (state?.reason ?? "") : "",
      sandboxTier,
    };
  };
  /** What a subagent of the thread asks the user, as the thread's row says. */
  const childRequestOf = (threadId: string) =>
    store.getState().shell?.threads.find((thread) => thread.id === threadId)?.childRequest;

  /** The open thread's project, from the sidebar's row while its detail loads. */
  const selectedProjectId = (): string | null => {
    const current = store.getState();
    if (current.selection?.kind !== "thread") return null;
    const id = current.selection.id;
    if (current.detail?.id === id) return current.detail.projectId;
    return current.shell?.threads.find((thread) => thread.id === id)?.projectId ?? null;
  };
  /** The project the prompt is written in. */
  const promptProjectId = (): string | null => {
    const page = openPage();
    return newDraft ? newDraft.projectId : page ? pageProjectId(page) : selectedProjectId();
  };
  const pageModel = (page: ComposerPage): ModelSelection | null => {
    const chosen = pageChoices.get(page.key)?.modelSelection;
    if (chosen) return runnable(resolveModelSelection(modelOptions, chosen) ?? chosen);
    const projectId = pageProjectId(page);
    const latest = (store.getState().shell?.threads ?? [])
      .filter((thread) => thread.projectId === projectId && !thread.archivedAt)
      .toSorted((a, b) => b.updatedAt.localeCompare(a.updatedAt))[0];
    const carried = latest
      ? (modelOverrides.get(latest.id)?.selection ?? latest.modelSelection)
      : null;
    const selection =
      newThreadModel(projectId, pageProject(page)) ??
      carried ??
      [...lastUsedModels.values()].at(-1) ??
      null;
    return runnable(
      selection ? (resolveModelSelection(modelOptions, selection) ?? selection) : null,
    );
  };
  const fallbackDismissals = createFallbackDismissals(
    options.dismissedFallbacks ?? memoryMutedThreads(),
  );
  /** The machine a project is on, named the same whether or not the environment is in a cluster. */
  const machineOf = (project: ProjectRow): string => {
    const home = store.getState().shell?.machines?.[0]?.id;
    return project.machineId === undefined || project.machineId === home
      ? (options.environmentId?.() ?? home ?? "")
      : project.machineId;
  };
  /**
   * The default the prompt's new thread does without, while `model` is there in its place:
   * its project's MC chose the fallback and the user picked no model.
   */
  const spentDefault = (model: ModelSelection | null) => {
    const page = newDraft ? null : openPage();
    const picked = newDraft
      ? newDraft.pickedModel && runsThere(newDraft, newDraft.pickedModel)
      : page && pageChoices.get(page.key)?.modelSelection;
    if (picked) return null;
    const project: ProjectRow | null = page ? pageProject(page) : newProject();
    const fallback = project?.newThreadFallback;
    const instead = project?.newThreadModelSelection;
    if (!project || !fallback || !model) return null;
    // An account that cannot run here was replaced by another (`runnable`).
    if (instead?.instanceId !== model.instanceId || instead.model !== model.model) return null;
    return {
      machineId: machineOf(project),
      model: fallback.defaultModelSelection,
      resetsAt: fallback.resetsAt,
    };
  };
  /** The same, unless the user dismissed its notice for this usage window. */
  const fallbackNotice = (model: ModelSelection | null) => {
    const spent = spentDefault(model);
    return spent && !fallbackDismissals.dismissed(spent, nowMs()) ? spent : null;
  };
  /** Takes the default after all, as the user's own pick: unpicked, the MC falls back again. */
  const useFallbackDefault = () => {
    const spent = fallbackNotice(activeModel());
    if (!spent) return;
    const selection = spent.model;
    const page = openPage();
    if (newDraft) {
      if (!runsThere(newDraft, selection)) {
        store.setStatus(
          `${newProject()?.title}'s machine cannot run ${newThreadModelLabel(selection)}.`,
          "warning",
        );
        return;
      }
      newDraft = { ...newDraft, pickedModel: selection };
    } else if (page) choosePage(page, { modelSelection: selection });
    store.setStatus(`Model → ${selection.model} (next turn)`, "success");
    publish();
  };
  const dismissFallback = () => {
    const spent = fallbackNotice(activeModel());
    if (!spent) return;
    fallbackDismissals.dismiss(spent);
    publish();
  };
  /** A default with no reset time has usage again once some project's new threads start on it. */
  const settleFallbacks = () =>
    fallbackDismissals.settle((key) => {
      const rows = projects() as ReadonlyArray<ProjectRow>;
      const names = (row: ProjectRow, model: ModelSelection | null | undefined) =>
        !!model && spentDefaultKey({ machineId: machineOf(row), model }) === key;
      return (
        rows.some((row) => !row.newThreadFallback && names(row, row.newThreadModelSelection)) &&
        !rows.some((row) => names(row, row.newThreadFallback?.defaultModelSelection))
      );
    });
  const pageRuntime = (page: ComposerPage): RuntimeMode =>
    pageChoices.get(page.key)?.runtimeMode ??
    newThreadRuntime(pageProjectId(page), pageProject(page));
  const pageInteraction = (page: ComposerPage): ProviderInteractionMode =>
    pageChoices.get(page.key)?.interactionMode ?? "default";
  const choosePage = (
    page: ComposerPage,
    choice: NonNullable<ReturnType<typeof pageChoices.get>>,
  ) => pageChoices.set(page.key, { ...pageChoices.get(page.key), ...choice });
  const activeModel = () => {
    if (newDraft) return newModel();
    const page = openPage();
    if (page) return pageModel(page);
    const detail = selectedDetail();
    return detail ? threadModel(detail) : null;
  };
  const newProject = () =>
    newDraft?.projectId
      ? (projects().find((project) => project.id === newDraft!.projectId) ?? null)
      : null;
  const composerCwd = () => {
    if (newDraft) {
      return (
        (newDraft.workspaceMode === "current" ? newDraft.worktreePath : null) ??
        newProject()?.workspaceRoot ??
        process.cwd()
      );
    }
    const page = openPage();
    if (page) return pageProject(page)?.workspaceRoot ?? process.cwd();
    const detail = selectedDetail();
    if (!detail) return process.cwd();
    return (
      detail.worktreePath ??
      projects().find((project) => project.id === detail.projectId)?.workspaceRoot ??
      process.cwd()
    );
  };

  /**
   * The folder whose skills and commands are offered. A worktree that was removed (the MC
   * finds no checkout there) is made again from its project before the next turn, so its
   * project's stand in for it.
   */
  const skillsCwd = () => {
    const detail = newDraft || openPage() ? null : selectedDetail();
    if (!detail?.worktreePath || store.getState().vcsStatus?.isRepo !== false) return composerCwd();
    return (
      projects().find((project) => project.id === detail.projectId)?.workspaceRoot ?? composerCwd()
    );
  };

  // ── Publishing ───────────────────────────────────────────────────────────

  const autoRows = (text: string) => {
    const surface = composerSurfaceWidth(options.chatWidth());
    return Math.min(
      COMPOSER_MAX_EDITOR_ROWS,
      Math.max(COMPOSER_MIN_EDITOR_ROWS, countWrappedComposerLines(text, Math.max(1, surface - 4))),
    );
  };

  const composerState = (): TuiComposerState => {
    const key = target();
    const draft = draftFor(key);
    const page = openPage();
    const detail = newDraft || page ? null : selectedDetail();
    const working = page ? page.agentActive : !!detail && isWorking(detail);
    const pendingUserInputCount = detail ? derivePendingUserInputs(detail.activities).length : 0;
    const pendingApprovalCount = detail ? derivePendingApprovals(detail.activities).length : 0;
    const model = activeModel();
    // An effort the prompt asks for (Ultrathink) is the one shown.
    const unreported = detail !== null && effortUnreported(detail);
    const levels = unreported ? null : reasoningChoicesForSelection(modelOptions, model);
    const effort =
      promptEffort(modelOptions, model, draft.text)?.value ?? levels?.selectedId ?? null;
    const readout = model && effort ? effortReadout(modelOptions, model, effort) : null;
    const effortBars =
      (options.effortDisplay?.() ?? "label") === "bars" ? (readout?.bars ?? null) : null;
    // The bars rise left to right; the lit ones are the level.
    const effortChip = () =>
      effortBars
        ? styled(
            chunk("effort ", { fg: palette.dim }),
            chunk(barGlyphs(effortBars.count).slice(0, effortBars.filled), { fg: palette.text }),
            chunk(barGlyphs(effortBars.count).slice(effortBars.filled), { fg: palette.dim }),
            chunk(" ▾", { fg: palette.text }),
          )
        : !effort && levels
          ? // Nothing chosen and no default to name: the control goes by what it chooses.
            footerChip(null, levels.label, { muted: true, dropdown: true })
          : footerChip(
              "effort",
              // "Max (capped to Extra High)" would push the permissions off a narrow footer.
              (readout?.label ?? effort ?? "—").replace(/ \(capped to (.+)\)$/, " → $1"),
              { muted: !effort, dropdown: true },
            );
    const interactionMode: ProviderInteractionMode = newDraft
      ? newDraft.interactionMode
      : page
        ? pageInteraction(page)
        : detail
          ? threadInteraction(detail)
          : "default";
    const runtimeMode: RuntimeMode = newDraft
      ? draftRuntime(newDraft)
      : page
        ? pageRuntime(page)
        : (detail?.runtimeMode ?? "full-access");
    const project = newProject();
    const away = awayMachine();
    const placeholder = newDraft
      ? project
        ? `What should we build in ${project.title}?`
        : "What should we build?"
      : page
        ? page.on === "deck"
          ? `Ask an agent about the deck ${page.title}`
          : `Write on ${page.title}, / for a kind of block, or @agent to ask an agent`
        : detail
          ? "Ask anything, @tag files/folders, $use skills, or / for commands"
          : store.getState().selection?.kind === "project"
            ? threadKeys()
              ? `Enter to expand · ${threadKeys()} to pick a thread`
              : "Enter to expand, then pick a thread"
            : away
              ? `${away} is offline`
              : threadKeys()
                ? `Select a thread with ${threadKeys()} or click`
                : "Click a thread to select it";
    const surfaceWidth = composerSurfaceWidth(options.chatWidth());
    const compact = surfaceWidth < COMPACT_SURFACE_WIDTH;
    // A page's agent asks its questions in its thread.
    const question = newDraft || page ? null : (options.question?.() ?? null);
    const answering = question !== null;
    const mode = options.mode();
    // The OpenTUI client also drops the editor while a send is pending, which
    // loses what the user types meanwhile; only a checkout switch does here.
    const inputFocused =
      (mode === "compose" ||
        mode === "newThread" ||
        mode === "userInput" ||
        mode === "pagePrompt") &&
      !switchPending;
    const attachments = [
      ...(draft.stored ?? []).map(({ attachment }): TuiComposerAttachment => ({
        id: attachment.id,
        name: attachment.name,
        label: clip(printable(attachment.name), ATTACHMENT_CHIP_WIDTH - 2),
        failed: false,
        image: null,
      })),
      ...draft.images.map((image): TuiComposerAttachment => ({
        id: image.relativePath,
        name: image.upload.name,
        label: clip(image.upload.name, ATTACHMENT_CHIP_WIDTH - 2),
        failed: false,
        image: options.inlineImages && image.preview ? { source: image.preview.source } : null,
      })),
      ...(draft.files ?? []).map(({ id, name }): TuiComposerAttachment => {
        const phase = uploads.status(id)?.phase;
        return {
          id,
          name,
          label: clip(
            `${phase === "done" || phase === "failed" ? "" : "⇡ "}${printable(name)}`,
            ATTACHMENT_CHIP_WIDTH - 2,
          ),
          failed: phase === "failed",
          image: null,
        };
      }),
    ];
    const failedUpload = (draft.files ?? []).flatMap(({ id }) => {
      const upload = uploads.status(id);
      return upload?.phase === "failed" ? [upload.reason] : [];
    })[0];
    const visibleCount = Math.max(
      1,
      Math.min(4, Math.floor(surfaceWidth / (ATTACHMENT_CHIP_WIDTH + 1))),
    );
    const hiddenCount = Math.max(0, attachments.length - visibleCount);
    const hasText = draft.text.length > 0 || attachmentCount(draft) > 0;
    const context = page ? pageContext(page) : composerContext(detail);
    const references = referencesIn(draft).map((path) => ({
      path,
      label: clip(pathLine(`@${path}`), 28),
    }));
    const models = modelsIn(draft.text, namedModels()).map((model) => ({
      token: model.token,
      label: modelChip(model),
    }));
    const elsewhere = threadsElsewhere(draft, promptMachine());
    const contexts = (draft.contexts ?? []).map((record) => {
      const away = elsewhere.find((thread) => thread === record);
      return {
        id: record.contextId as string,
        kind: record.kind as string,
        label: away
          ? `${clip(record.label, 24)} · ${clip(machineLabel(away.environmentId), 16)}`
          : clip(record.label, 32),
      };
    });
    const citations = (draft.citations ?? []).map(({ id, citation }) => ({
      id,
      label: clip(`“${citation.comment ?? citation.text}”`.replace(/\s+/g, " "), 32),
      commented: citation.comment !== undefined,
    }));
    // Why the message is still in the prompt outranks the provider's standing notice.
    const refused = key === null ? undefined : sendFailures.get(key);
    // Being offline stops explaining itself once the connection is back.
    const failure = refused === OFFLINE_REASON && !options.offline?.() ? undefined : refused;
    const notice =
      failure !== undefined
        ? `Not sent: ${failure}${failedUpload ? " ↻ uploads it again." : ""}`
        : draft.editing
          ? "editing queued message · Esc to cancel"
          : failedUpload
            ? `${failedUpload} ↻ uploads it again.`
            : ((key === null ? undefined : resumeRefusal(key, detail)) ??
              providerNotice(model) ??
              elsewhereNotice(elsewhere));
    // Wrapped to the box by word, so the way to fix it is never cut off.
    const noticeRoom = Math.max(8, surfaceWidth - 6);
    const noticeLines: string[] = [];
    if (notice) {
      let line = "";
      for (const word of printable(notice).split(" ")) {
        if (line !== "" && Bun.stringWidth(`${line} ${word}`) > noticeRoom) {
          noticeLines.push(line);
          line = word;
        } else line = line === "" ? word : `${line} ${word}`;
      }
      noticeLines.push(line);
    }
    const fallback = fallbackRows(model, noticeRoom);
    // A subagent of the open thread asks the user something, which only its own thread answers.
    const asked = detail ? childRequestOf(detail.id) : undefined;
    const childQuestion = asked ? (options.childQuestion?.() ?? null) : null;
    const askedOpen = asked?.kind === "approval" ? "Review" : "Answer";
    const besideAsks = !asked && detail ? rowOf(detail.id)?.sideChatRequest : undefined;
    const childRequest =
      (besideAsks && {
        text: `Side chat needs ${besideAsks.kind === "approval" ? "approval" : "an answer"}`,
        open: besideAsks.kind === "approval" ? "Review" : "Answer",
        action: "thread.open" as const,
        payload: { key: threadKey(besideAsks.threadId) },
      }) ||
      (asked &&
        !childQuestion?.open && {
          text: clip(
            childQuestion?.text.replace(/\s+/g, " ") ??
              (asked.kind === "approval"
                ? "A subagent needs approval"
                : "A subagent needs an answer"),
            Math.max(8, noticeRoom - askedOpen.length - 3),
          ),
          open: askedOpen,
          action: childQuestion ? ("userInput.reopen" as const) : ("thread.open" as const),
          payload: { key: threadKey(asked.threadId) },
        });
    const shownLimits =
      limitsShown !== null && limitsShown.key === key ? limitRows(limitsShown.driver) : [];
    const freshNotice = startsFresh(key) ? "The next message starts a fresh session" : null;
    chromeParts = {
      question: question ? question.visibleOptions + 4 : 0,
      attachments: attachments.length === 0 ? 0 : options.inlineImages ? 4 : 1,
      compact: compact ? 1 : 0,
      context: context ? 1 : 0,
      notice:
        noticeLines.length +
        (childRequest ? 1 : 0) +
        (fallback ? fallback.lines.length + 1 : 0) +
        shownLimits.length +
        (freshNotice ? 1 : 0),
      references:
        references.length + models.length + contexts.length + citations.length > 0 ? 1 : 0,
    };
    const chromeRows =
      4 +
      chromeParts.question +
      chromeParts.attachments +
      chromeParts.compact +
      chromeParts.context +
      chromeParts.notice +
      chromeParts.references;
    // What is asked in a side chat neither stops nor steers the turn that runs here.
    const stops = working && askedBeside(draft) === null;
    const footerWidth = Math.max(1, surfaceWidth - 2);
    const showOptions = footerWidth >= 24;
    const compacts = compactChip();
    const keeps = key !== null && keepsHistory.has(key);
    return {
      target: key,
      routeKind: newDraft ? "draft" : "server",
      text: draft.text,
      cursor: draft.text.length,
      attachments,
      placeholder,
      canSend:
        (newDraft !== null || page !== null || detail !== null) &&
        !replyPending &&
        !sendingDraft() &&
        holdsAnything(draft),
      isRunning: working,
      isSendBusy: replyPending || sendingDraft(),
      isSending: (replyPending && replyKey === key) || (sendingDraft() && key === NEW_TARGET),
      pendingApprovalCount,
      pendingUserInputCount,
      // The legacy footer lets Stop win, which hides Submit answer behind a
      // running turn (a question always arrives mid-turn) and labels Esc as
      // stop while Esc defers the question; the open question wins here.
      primaryAction: answering ? "Submit answer" : stops ? "Stop" : "Send",
      selectedInstanceId: model?.instanceId ?? null,
      selectedModel: model?.model ?? null,
      effort,
      effortBars,
      options: modelOptionStates(modelOptions, model),
      interactionMode,
      interactionModeLabel: interactionModeLabel(interactionMode),
      runtimeMode,
      runtimeModeLabel: runtimeModeLabel(runtimeMode),
      runtimeModes: RUNTIME_MODES.map((mode) => ({
        value: mode,
        label: RUNTIME_MODE_META[mode].label,
        description: RUNTIME_MODE_META[mode].description,
      })),
      namesAccess: !!newDraft || !!page || !!detail,
      ...sandboxIn(promptProjectId()),
      compact,
      rows: rowsOverride ?? autoRows(draft.text),
      surfaceWidth,
      inputFocused,
      answering,
      caption: question
        ? styled(
            question.visibleOptions > 0
              ? chunk("pick an option above, then Enter to submit", { fg: palette.dim })
              : null,
          )
        : styled(
            chunk(promptKey(), { fg: palette.accent }),
            draft.text.length > 0
              ? chunk(draft.text, { fg: palette.text })
              : chunk(placeholder, { fg: palette.dim }),
          ),
      references,
      models,
      contexts,
      citations,
      visibleAttachments: attachments.slice(0, visibleCount),
      moreAttachments: hiddenCount > 0 ? `+${hiddenCount} more` : "",
      footer: {
        model: footerChip("model", modelButtonLabel(model), { muted: !model, dropdown: true }),
        effort: effortChip(),
        access: footerChip(
          keyName("composer.runtimePicker.toggle"),
          runtimeModeLabel(runtimeMode),
          { dropdown: true },
        ),
        mode: footerChip(
          keyName("composer.interactionMode.toggle"),
          interactionModeLabel(interactionMode),
          {
            active: interactionMode === "plan",
          },
        ),
        compactModel: styled(
          chunk("model ", { fg: palette.dim }),
          chunk(clip(modelButtonLabel(model), Math.max(1, footerWidth - (showOptions ? 18 : 8))), {
            fg: model ? palette.text : palette.dim,
          }),
          chunk(" ▾", { fg: palette.dim }),
        ),
        showOptions,
        compact:
          compacts === null
            ? null
            : footerChip(
                keyName("composer.compactFirst.toggle"),
                `${keeps ? "Keep" : "Compact"} ${formatTokens(compacts)}`,
                { active: !keeps, muted: keeps },
              ),
        primary: answering
          ? styled(
              chunk(`▸ ${question?.primary ?? "Submit answer"}`, {
                fg: question?.ready === false ? palette.dim : palette.accent,
              }),
              chunk(" ⏎", { fg: palette.dim }),
            )
          : stops
            ? styled(chunk("■ Stop", { fg: palette.error }), chunk(" Esc", { fg: palette.dim }))
            : styled(
                chunk("▸ Send", { fg: hasText ? palette.accent : palette.dim }),
                chunk(" ⏎", { fg: palette.dim }),
              ),
      },
      context,
      notice,
      noticeLines,
      childRequest: childRequest || null,
      fallback,
      limitLines: shownLimits.map(plainText),
      limitRows: shownLimits,
      freshNotice,
      chromeRows,
    };
  };

  /** The name the model control shows: the one the user would say, else the slug. */
  const modelButtonLabel = (model: ModelSelection | null): string => {
    if (!model) return "—";
    const option = modelOptions.find(
      (candidate) => candidate.instanceId === model.instanceId && candidate.model === model.model,
    );
    return option?.buttonLabel ?? option?.label ?? model.model;
  };

  /** The account a selection runs on, as the user knows it. */
  const providerLabel = (model: ModelSelection): string => {
    const provider = providers.find((candidate) => candidate.instanceId === model.instanceId);
    if (provider) return providerName(provider);
    return (
      modelOptions.find((option) => option.instanceId === model.instanceId)?.providerLabel ??
      model.instanceId
    );
  };

  /**
   * A model or its account by name where a new thread runs: on another machine by that
   * machine's own list, once it has answered.
   */
  const accountThere = (model: ModelSelection): ServerProvider | undefined => {
    const there = newDraft?.providersThere;
    return Array.isArray(there)
      ? (there as ReadonlyArray<ServerProvider>).find(
          (entry) => entry.instanceId === model.instanceId,
        )
      : undefined;
  };
  const newThreadModelLabel = (model: ModelSelection): string => {
    const account = accountThere(model);
    const listed = account ? flattenModelOptions([account]) : modelOptions;
    return (
      listed.find(
        (option) => option.instanceId === model.instanceId && option.model === model.model,
      )?.label ?? model.model
    );
  };
  const newThreadAccountLabel = (model: ModelSelection): string => {
    const account = accountThere(model);
    return account ? providerName(account) : providerLabel(model);
  };

  /** The fallback notice wrapped to `room`, its actions on the last row while they fit there. */
  const fallbackRows = (
    model: ModelSelection | null,
    room: number,
  ): TuiComposerState["fallback"] => {
    const spent = fallbackNotice(model);
    if (!model || !spent) return null;
    const wanted = newThreadModelLabel(spent.model);
    // One account can be out of usage for one of its models only.
    const who =
      spent.model.instanceId === model.instanceId ? wanted : newThreadAccountLabel(spent.model);
    const resets =
      spent.resetsAt === null
        ? ""
        : ` · resets ${formatUpcomingTimestamp(spent.resetsAt, options.timestampFormat?.() ?? "locale", nowMs())}`;
    const lines = wrapCells(
      `Using ${newThreadModelLabel(model)}: ${who} is out of usage${resets}`,
      room,
    );
    const use = clip(printable(`Use ${wanted}`), Math.max(1, room - 4));
    const last = lines.at(-1) ?? "";
    // " [Use …]" and " ×".
    const fits = Bun.stringWidth(last) + Bun.stringWidth(use) + 5 <= room;
    return { lines: fits ? lines.slice(0, -1) : lines, lastLine: fits ? last : "", use };
  };

  /** Why the selected model's provider cannot run a turn right now, and how to fix it. */
  const providerNotice = (model: ModelSelection | null): string | null => {
    const projectId = promptProjectId();
    const provider = model
      ? providersIn(projectId).find((candidate) => candidate.instanceId === model.instanceId)
      : undefined;
    if (!provider) return null;
    const name = providerName(provider);
    if (switchesIn(projectId)[provider.instanceId] === false) {
      return `${name} is turned off for this project: turn it on in Project settings, or pick another model.`;
    }
    const palette = keyName("palette.open");
    const then = `then ${palette === null ? "" : `${palette} → `}Refresh providers`;
    if (provider.enabled === false) {
      return `${name} is disabled: enable it in provider settings, ${then}.`;
    }
    if (provider.auth?.status === "unauthenticated") {
      return `${name} needs sign-in: ${provider.message ?? `sign in to ${name} on this machine`}, ${then}.`;
    }
    return null;
  };

  /** ComposerFooter's Chip: a dim (accent when active) key hint, then the label. */
  const footerChip = (
    keyHint: string | null,
    label: string,
    flags: { readonly active?: boolean; readonly muted?: boolean; readonly dropdown?: boolean },
  ): StyledText =>
    styled(
      keyHint !== null && chunk(`${keyHint} `, { fg: flags.active ? palette.accent : palette.dim }),
      chunk(`${label}${flags.dropdown ? " ▾" : ""}`, {
        fg: flags.active ? palette.accent : flags.muted ? palette.dim : palette.text,
      }),
    );

  /** ComposerDock's context: the draft's workspace and base, or the thread's checkout. */
  const composerContext = (detail: OrchestrationThread | null): TuiComposerContext | null => {
    const room = Math.max(1, Math.floor((composerSurfaceWidth(options.chatWidth()) - 1) / 2));
    const row = (workspace: string, branch: string, pickable: boolean): TuiComposerContext => ({
      workspace: clip(`${workspace}${pickable ? " ▾" : ""}`, room),
      branch: clip(`branch ${branch}${pickable ? " ▾" : ""}`, room),
      pickable,
    });
    if (newDraft?.plainFolder) {
      return {
        workspace: clip("Project folder", room),
        branch: clip("not a Git repository", room),
        pickable: false,
      };
    }
    if (newDraft?.cloning) {
      return {
        workspace: clip(workspaceLabelFor(newDraft), room),
        branch: clip("still being cloned", room),
        pickable: false,
      };
    }
    if (newDraft) {
      return row(workspaceLabelFor(newDraft), newDraft.branch ?? "(current)", true);
    }
    const vcsStatus = store.getState().vcsStatus;
    if (!detail || !vcsStatus?.isRepo) return null;
    return row(
      detail.worktreePath ? "Worktree checkout" : "Local checkout",
      vcsStatus.refName ?? detail.branch ?? "(detached)",
      false,
    );
  };

  /** A page's context: where an ask runs (a click picks the project) and what words write. */
  const pageContext = (page: ComposerPage): TuiComposerContext => {
    const room = Math.max(1, Math.floor((composerSurfaceWidth(options.chatWidth()) - 1) / 2));
    const project = pageProject(page);
    const where = project ? `ask runs in ${project.title}` : "an ask has nowhere to run";
    return {
      workspace: clip(`${where} ▾`, room),
      branch: clip(`${page.writes} ▾`, room),
      pickable: true,
    };
  };

  const workspaceLabelFor = (current: NewDraft) =>
    current.workspaceMode === "new-worktree"
      ? "New worktree"
      : current.worktreePath
        ? "Current worktree"
        : "Project workspace";

  const newThreadState = (): TuiNewThreadState | null => {
    if (!newDraft) return null;
    const current = newDraft;
    return {
      draftId: current.draftId,
      projectKey: current.projectId ? projectKey(current.projectId) : null,
      projectName: newProject()?.title ?? current.projectId,
      workspaceMode: current.workspaceMode,
      workspaceLabel: workspaceLabelFor(current),
      branch: current.branch,
      worktreePath: current.worktreePath,
      refsStatus: current.refsStatus,
      plainFolder: current.plainFolder === true,
      refs: current.refs.map((ref) => ({
        name: ref.name,
        current: ref.current,
        worktreePath: ref.worktreePath,
        selected: ref.name === current.branch,
      })),
      pending: switchPending || sendingDraft(),
    };
  };

  /** How to pin the project the highlighted row is, if it is one. */
  const highlightedPin = (shown: Picker | null) => {
    const value = shown?.options[shown.index]?.value;
    if (value === undefined) return null;
    if (shown?.kind === "project-scope") return options.pinning?.(scopeOf(value)[0] ?? "") ?? null;
    return shown?.request?.projects ? (options.pinning?.(value) ?? null) : null;
  };
  /**
   * The keys on SelectOverlay's title row, after "<title> ▸ ": the model picker's
   * favourite and hide chords too. The least needed go first when the row is narrow.
   */
  const pickerHint = (shown: Picker) => {
    const pin = highlightedPin(shown);
    const room = (options.popover?.() ?? { width: 80 }).width - [...`${shown.title} ▸ `].length;
    const key = (action: string, what: string, rank: number) => {
      const chord = options.selectKey?.(action);
      return chord ? [{ text: `${chord} ${what}`, rank }] : [];
    };
    return fitHint(
      [
        { text: "↑/↓ or click", rank: 0 },
        {
          text: `Enter ${shown.request?.verbs?.enter ?? (shown.kind === "project-scope" ? "only this" : "apply")}`,
          rank: 2,
        },
        ...(shown.kind === "model"
          ? [...key("select.favorite", "favourite", 4), ...key("select.hide", "hide/show", 3)]
          : []),
        ...(shown.kind === "project-scope" ? key("select.toggle", "add/remove", 3) : []),
        ...(pin ? key("select.pin", pin.label.toLowerCase(), 4) : []),
        { text: `Esc ${shown.request?.verbs?.escape ?? "cancel"}`, rank: 1 },
      ],
      room,
    );
  };
  /** An option with a description of its own takes two rows; a list without any, one each. */
  const rowsPerOption = (current: Picker) =>
    current.options.some((option) => option.description && option.description !== option.label)
      ? 2
      : 1;
  const viewport = () => options.popover?.() ?? { width: 80, maxRows: 10 };
  // The last detail wrapped: every publish asks again while its picker is open.
  let wrapped = { text: "", width: 0, lines: [] as ReadonlyArray<string> };
  const detailLines = (current: Picker): ReadonlyArray<string> => {
    const text = current.status === "ready" ? current.options[current.index]?.detail : undefined;
    if (!text) return [];
    const width = Math.max(8, viewport().width);
    if (wrapped.text !== text || wrapped.width !== width) {
      wrapped = { text, width, lines: wrapCells(text, width) };
    }
    return wrapped.lines;
  };
  /**
   * How the popover's rows are shared: the list keeps at least a third (and one
   * option) when a long detail wants them all, and a detail that does not fit
   * gives a row to saying so.
   */
  const pickerWindow = (current: Picker) => {
    // A searchable list's field takes a row of the budget too.
    const room = viewport().maxRows - (isSearchable(current) ? 1 : 0);
    const each = rowsPerOption(current);
    const lines = detailLines(current);
    const listRoom =
      lines.length === 0 ? room : Math.max(room - lines.length, Math.floor(room / 3));
    const list = Math.max(1, Math.floor(listRoom / each));
    const left = Math.max(1, room - Math.min(list, current.options.length) * each);
    const size = lines.length > left ? Math.max(1, left - 1) : lines.length;
    const last = Math.max(0, lines.length - size);
    return { list, lines, size, from: Math.min(current.detailFrom ?? 0, last), last };
  };
  /** SelectOverlay's window: as many options as the popover holds, around the highlighted one. */
  const selectRows = (current: Picker): TuiSelectState["rows"] => {
    if (current.status !== "ready") return [];
    const labelRoom = Math.max(8, viewport().width - 6);
    const window = pickerWindow(current).list;
    const start = Math.min(
      Math.max(0, current.index - Math.floor(window / 2)),
      Math.max(0, current.options.length - window),
    );
    return current.options.slice(start, start + window).map((option, offset) => {
      const index = start + offset;
      const active = index === current.index;
      const description =
        option.description && option.description !== option.label ? option.description : null;
      return {
        index,
        active,
        name: styled(
          chunk(active ? "▸ " : "  ", { fg: active ? palette.accent : palette.dim }),
          ...(option.checked === undefined
            ? []
            : [chunk(option.checked ? "✓ " : "  ", { fg: palette.accent })]),
          chunk(clip(option.label, labelRoom), {
            fg: active && !option.disabled ? palette.text : palette.dim,
            ...(option.href ? { link: option.href, underline: true } : {}),
          }),
        ),
        description: description
          ? styled(
              chunk(`    ${clip(description, labelRoom)}`, {
                fg: active ? palette.bg : palette.dim,
              }),
            )
          : null,
      };
    });
  };

  const detailState = (current: Picker) => {
    const { lines, size, from } = pickerWindow(current);
    return {
      detail: lines.slice(from, from + size),
      detailMore:
        lines.length > size ? `${from + 1}–${from + size} of ${lines.length} · PgUp/PgDn` : "",
    };
  };
  const scrollDetail = (pages: number) => {
    if (!picker) return false;
    const { size, from, last } = pickerWindow(picker);
    if (last === 0) return false;
    picker = { ...picker, detailFrom: Math.min(last, Math.max(0, from + pages * size)) };
    publish();
    return true;
  };

  const selectState = (): TuiSelectState =>
    picker
      ? {
          open: true,
          kind: picker.kind,
          title: picker.title,
          hint: pickerHint(picker),
          status: picker.status,
          options: picker.options.map(({ label, description, disabled, checked }) => ({
            label,
            description,
            ...(disabled ? { disabled } : {}),
            ...(checked === undefined ? {} : { checked }),
          })),
          index: picker.index,
          searchable: isSearchable(picker),
          query: picker.query ?? "",
          emptyText:
            picker.query && picker.kind === "model"
              ? "No models found"
              : picker.query && picker.request?.noMatchText
                ? picker.request.noMatchText
                : (picker.request?.emptyText ?? "nothing to choose"),
          rows: selectRows(picker),
          ...detailState(picker),
        }
      : {
          open: false,
          kind: null,
          title: "",
          hint: "",
          status: "empty",
          options: [],
          index: 0,
          searchable: false,
          query: "",
          emptyText: "nothing to choose",
          rows: [],
          detail: [],
          detailMore: "",
        };
  /**
   * The model picker is searchable once it has models to search (and while a search
   * finds none); a choice picker when its asker says so.
   */
  const isSearchable = (shown: Picker) =>
    shown.kind === "model"
      ? shown.status === "ready" || (shown.query ?? "") !== ""
      : shown.request?.searchable === true;
  const pickerRows = () =>
    picker
      ? Math.max(picker.options.length, 1) * rowsPerOption(picker) +
        detailLines(picker).length +
        3 +
        (isSearchable(picker) ? 1 : 0)
      : 0;
  /** A choice's options whose label or description holds the query (all of them when empty). */
  const narrow = (spec: PickRequest, query: string): SelectOption[] => {
    if (spec.listsOwn) return spec.options.map(selectOption);
    const needle = query.trim().toLowerCase();
    const found = (option: PickRequest["options"][number]) =>
      needle === "" ||
      option.label.toLowerCase().includes(needle) ||
      (!option.command && (option.description ?? "").toLowerCase().includes(needle));
    const matches = spec.options.filter(found);
    // A search is for what the list holds: its commands come after that.
    return (
      needle === ""
        ? matches
        : [...matches.filter((each) => !each.command), ...matches.filter((each) => each.command)]
    )
      .concat(needle === "" && spec.trailing ? [spec.trailing] : [])
      .map(selectOption);
  };
  /** Narrow a searchable menu to the options whose label or description holds the query. */
  const searchMenu = (query: string) => {
    const spec = picker?.request;
    if (!picker || !spec?.searchable) return;
    if (spec.leaves?.(query)) {
      closePicker();
      setDraft(target(), (draft) => ({ ...draft, text: `${draft.text}${query}` }));
      options.onTextCompleted?.(draftFor(target()).text);
      return;
    }
    const needle = query.trim().toLowerCase();
    const matches = spec.listsOwn ? [] : narrow(spec, query);
    picker = {
      ...picker,
      query,
      options: matches,
      // Searching starts at the top; an emptied search goes back to where the menu opened.
      index:
        needle === "" && spec.index !== undefined
          ? Math.min(Math.max(0, spec.index), Math.max(0, matches.length - 1))
          : 0,
      status: matches.length > 0 ? "ready" : "empty",
    };
    spec.onSearch?.(query);
    publish();
  };

  let lastComposer = "";
  let lastNewThread = "";
  let lastRows = 0;
  let lastChrome = 0;
  let lastSelect = "";
  let lastPickerRows = 0;
  let shownModels = named;
  const publish = () => {
    uploads.sync();
    const composer = composerState();
    if (named !== shownModels) {
      shownModels = named;
      options.onModels?.();
    }
    // Previews compare by size: stringifying their bytes on every keystroke is costly.
    const composerJson = JSON.stringify(composer, (_key, value: unknown) =>
      value instanceof Uint8Array ? value.byteLength : value,
    );
    if (composerJson !== lastComposer) {
      lastComposer = composerJson;
      state.set("composer", composer);
    }
    if (composer.rows !== lastRows || composer.chromeRows !== lastChrome) {
      lastRows = composer.rows;
      lastChrome = composer.chromeRows;
      options.onRowsChange?.(composer.rows);
    }
    const newThread = newThreadState();
    const newThreadJson = JSON.stringify(newThread);
    if (newThreadJson !== lastNewThread) {
      lastNewThread = newThreadJson;
      state.set("newThread", newThread);
    }
    const select = selectState();
    const selectJson = JSON.stringify(select);
    if (selectJson !== lastSelect) {
      lastSelect = selectJson;
      state.set("select", select);
    }
    // A picker's options arrived or changed: the layout gives it its rows.
    if (pickerRows() !== lastPickerRows) {
      lastPickerRows = pickerRows();
      options.onRowsChange?.(composer.rows);
    }
  };

  // ── Pickers ──────────────────────────────────────────────────────────────

  const openPicker = (next: Picker) => {
    const before = picker?.request;
    picker = next;
    before?.onClose?.();
    options.setMode(next.request?.mode ?? "select");
    publish();
  };
  const closePicker = () => {
    if (!picker) return;
    const request = picker.request;
    picker = null;
    request?.onClose?.();
    if (options.mode() === (request?.mode ?? "select")) {
      options.setMode(request?.returnMode ?? "compose");
    }
    publish();
  };
  /** Opening the picker that is already open closes it (clicking a control twice). */
  const toggles = (kind: TuiSelectKind) => {
    if (picker?.kind !== kind) return false;
    closePicker();
    return true;
  };
  const updatePicker = (kind: TuiSelectKind, update: (current: Picker) => Picker) => {
    if (picker?.kind !== kind) return;
    picker = update(picker);
    publish();
  };
  /** The first option that can be chosen (0 when none can). */
  const firstChoosable = (list: ReadonlyArray<SelectOption>) =>
    Math.max(
      0,
      list.findIndex((option) => !option.disabled),
    );
  const selectOption = (option: PickRequest["options"][number]): SelectOption => ({
    ...option,
    description: option.description ?? "",
  });
  const pick: Composer["pick"] = (request) => {
    const list = [...request.options, ...(request.trailing ? [request.trailing] : [])].map(
      selectOption,
    );
    openPicker({
      request,
      kind: "choice",
      title: request.title,
      status: request.status ?? (list.length > 0 ? "ready" : "empty"),
      options: list,
      index:
        request.index === undefined
          ? firstChoosable(list)
          : Math.min(Math.max(0, request.index), Math.max(0, list.length - 1)),
    });
    let asked = request;
    return (next) => {
      // Closed, or another choice took its place: nothing to update.
      if (!picker || picker.request !== asked) return;
      const under = picker.options[picker.index]?.value;
      asked = {
        ...asked,
        options: next.options,
        ...(next.emptyText === undefined ? {} : { emptyText: next.emptyText }),
      };
      const listed = narrow(asked, picker.query ?? "");
      const kept = listed.findIndex((option) => option.value === under && !option.disabled);
      picker = {
        ...picker,
        request: asked,
        title: next.title ?? picker.title,
        status: next.status ?? (listed.length > 0 ? "ready" : "empty"),
        options: listed,
        index: kept >= 0 ? kept : firstChoosable(listed),
      };
      publish();
    };
  };

  const loadModels = () =>
    track(
      client.listModels().then((models) => {
        if (!providersPushed) listedModels = models;
        relistModels();
        publish();
        return modelOptions;
      }),
    );

  // The providers whose older models the open model picker lists, and whether it lists the hidden ones.
  let legacyShown = new Set<string>();
  let hiddenShown = false;
  // What the model search holds; searching lists every model, older and hidden ones included.
  let modelQuery = "";
  const modelOptionRow = (
    option: ModelOption,
    marks: { favorite: boolean; hidden: boolean },
  ): SelectOption => {
    // Who bills the model, the version an alias runs, and whether the model is hidden.
    const description = [
      option.sourceLabel ?? option.providerLabel,
      option.resolvedModel,
      marks.hidden ? "hidden" : undefined,
    ]
      .filter(Boolean)
      .join(" · ");
    return {
      label: marks.favorite ? `★ ${option.label}` : option.label,
      description,
      value: JSON.stringify({ instanceId: option.instanceId, model: option.model }),
    };
  };
  /** What an update of its provider brings: choosing one goes to that provider's settings. */
  const behindUpdateRows = (needle: string): SelectOption[] =>
    modelsBehindUpdates(providers)
      .filter(({ label, providerLabel }) =>
        [label, providerLabel].some((text) => text.toLowerCase().includes(needle)),
      )
      .map(({ instanceId, label, providerLabel, minVersion }) => ({
        label,
        description: `update ${providerLabel} to v${minVersion} or newer to use it · settings ▸`,
        value: JSON.stringify({ updateOf: instanceId, label }),
      }));
  const modelPickerOptions = (models: ReadonlyArray<ModelOption>): SelectOption[] => {
    const needle = modelQuery.trim().toLowerCase();
    return [...offeredModelRows(models, needle), ...behindUpdateRows(needle)];
  };
  const offeredModelRows = (models: ReadonlyArray<ModelOption>, needle: string): SelectOption[] => {
    if (needle !== "") {
      return models
        .filter((option) =>
          [option.label, option.model, option.sourceLabel ?? "", option.providerLabel].some(
            (text) => text.toLowerCase().includes(needle),
          ),
        )
        .map((option) =>
          modelOptionRow(option, {
            favorite: isModelFavorite(settings, option.instanceId, option.model),
            hidden: isModelHidden(settings, option.instanceId, option.model),
          }),
        );
    }
    return modelPickerRows(models, legacyShown, settings, hiddenShown).map((row) => {
      if (row.kind === "model") {
        return modelOptionRow(row.option, {
          favorite: row.favorite === true,
          hidden: row.hidden === true,
        });
      }
      if (row.kind === "hiddenModels") {
        return {
          label: row.shown ? "Hide hidden models" : "Show hidden models",
          description: `${row.count} hidden model${row.count === 1 ? "" : "s"}`,
          value: JSON.stringify({ hiddenModels: true }),
        };
      }
      return {
        label: row.shown ? "Show less" : "Show more",
        description: `${row.providerLabel} · ${row.count} older model${row.count === 1 ? "" : "s"}`,
        value: JSON.stringify({ legacy: row.instanceId }),
      };
    });
  };
  const searchModels = (query: string) => {
    modelQuery = query;
    updatePicker("model", (current) => {
      const options = modelPickerOptions(offeredModels());
      return {
        ...current,
        query,
        options,
        index: 0,
        status: options.length > 0 ? "ready" : "empty",
      };
    });
  };
  /** Rebuild the open model picker's rows, the highlight staying on the same row when it is still listed. */
  const refreshModelPicker = (focus?: string) => {
    updatePicker("model", (current) => {
      if (current.status === "loading") return current;
      const at = focus ?? current.options[current.index]?.value;
      const options = modelPickerOptions(offeredModels());
      const row = options.findIndex((option) => option.value === at);
      return {
        ...current,
        options,
        status: options.length > 0 ? "ready" : "empty",
        index: row >= 0 ? row : Math.min(current.index, Math.max(0, options.length - 1)),
      };
    });
  };
  /** "Show more" lists a provider's older models in place; "Show less" folds them again. */
  const toggleLegacyModels = (instanceId: string) => {
    if (legacyShown.has(instanceId)) legacyShown.delete(instanceId);
    else legacyShown.add(instanceId);
    refreshModelPicker(JSON.stringify({ legacy: instanceId }));
  };
  const toggleHiddenModels = () => {
    hiddenShown = !hiddenShown;
    refreshModelPicker(JSON.stringify({ hiddenModels: true }));
  };
  /**
   * Favourite or hide the highlighted model of the open picker, or bring a hidden one
   * back, on the environment (`hal-c2.updateModelPreferences`): every client follows
   * through the settings the MC pushes, this picker included.
   */
  const changeModelPreference = (what: "favorite" | "hidden"): boolean => {
    if (picker?.kind !== "model") return false;
    const parsed = JSON.parse(picker.options[picker.index]?.value ?? "null") as {
      instanceId?: string;
      model?: string;
    } | null;
    if (!parsed?.instanceId || !parsed.model) return false;
    const { instanceId, model } = parsed;
    const change =
      what === "favorite"
        ? {
            type: "favorite",
            provider: instanceId,
            model,
            favorite: !isModelFavorite(settings, instanceId, model),
          }
        : {
            type: "hidden",
            provider: instanceId,
            model,
            hidden: !isModelHidden(settings, instanceId, model),
          };
    void track(
      client.mcCall("hal-c2.updateModelPreferences", { changes: [change] }).then(
        () => {},
        (error) =>
          store.setStatus(
            `could not save model preferences: ${error instanceof Error ? error.message : String(error)}`,
            "error",
          ),
      ),
    );
    return true;
  };

  /**
   * Has the MC look for models published since it last did. What it finds arrives as any other
   * change of its providers does, and the open picker lists it.
   */
  const checkForNewModels = () => {
    if (!catalogRefresh) return;
    // A check that fails leaves the models that are listed.
    void track(
      client.mcCall("server.refreshProviders", { modelCatalogOnly: true }).then(
        () => {},
        () => {},
      ),
    );
  };

  const openModelPicker = () => {
    if (toggles("model")) return;
    if (!newDraft && !openPage() && !selectedDetail()) return;
    checkForNewModels();
    const selection = activeModel();
    modelQuery = "";
    openPicker({
      kind: "model",
      title: "model",
      status: "loading",
      options: [],
      index: 0,
    });
    // Reload on every open: the server's provider list may have changed, and so may what a
    // project on another machine has turned off there. That machine may be slow to answer, so
    // the list does not wait for it.
    void track(askSwitches(promptProjectId()));
    void loadModels().then(
      () => {
        const models = offeredModels();
        // An older model that is the selection opens with its provider's older models shown.
        const chosen = models.find(
          (model) => model.instanceId === selection?.instanceId && model.model === selection.model,
        );
        legacyShown = new Set(chosen?.isLegacy === true ? [chosen.instanceId] : []);
        hiddenShown = false;
        const options = modelPickerOptions(models);
        const at = selection
          ? options.findIndex(
              (option) =>
                option.value ===
                JSON.stringify({ instanceId: selection.instanceId, model: selection.model }),
            )
          : -1;
        updatePicker("model", (current) => ({
          ...current,
          status: options.length > 0 ? "ready" : "empty",
          options,
          index: Math.max(0, at),
        }));
      },
      () => updatePicker("model", (current) => ({ ...current, status: "error" })),
    );
  };

  const openReasoningPicker = () => {
    const selection = activeModel();
    if ((!newDraft && !openPage() && !selectedDetail()) || !selection) {
      store.setStatus("Select a model first.", "info");
      return;
    }
    if (toggles("reasoning")) return;
    openPicker({
      kind: "reasoning",
      title: "effort",
      status: "loading",
      options: [],
      index: 0,
    });
    void loadModels().then(
      (models) => {
        const resolved = resolveModelSelection(models, selection) ?? selection;
        const result = reasoningChoicesForSelection(models, resolved);
        updatePicker("reasoning", (current) =>
          !result || result.choices.length === 0
            ? { ...current, status: "empty" }
            : {
                ...current,
                status: "ready",
                options: result.choices.map((choice) => ({
                  label: choice.label,
                  description: choice.description ?? result.descriptorId,
                  value: JSON.stringify({ descriptorId: result.descriptorId, choiceId: choice.id }),
                })),
                index: Math.max(
                  0,
                  result.choices.findIndex((choice) => choice.id === result.selectedId),
                ),
              },
        );
      },
      () => updatePicker("reasoning", (current) => ({ ...current, status: "error" })),
    );
  };

  const openRuntimePicker = () => {
    const detail = selectedDetail();
    const page = openPage();
    if (!newDraft && !page && !detail) return;
    if (toggles("runtime")) return;
    const runtimeMode = newDraft
      ? draftRuntime(newDraft)
      : page
        ? pageRuntime(page)
        : (detail?.runtimeMode ?? "full-access");
    openPicker({
      kind: "runtime",
      title: "access",
      status: "ready",
      options: RUNTIME_MODES.map((mode) => ({
        label: RUNTIME_MODE_META[mode].label,
        description: RUNTIME_MODE_META[mode].description,
        value: mode,
      })),
      index: Math.max(0, RUNTIME_MODES.indexOf(runtimeMode)),
    });
  };

  const openWorkspacePicker = () => {
    const page = openPage();
    if (page) {
      openPageProjectPicker(page);
      return;
    }
    if (!newDraft || newDraft.plainFolder) return;
    if (toggles("workspace")) return;
    openPicker({
      kind: "workspace",
      title: "workspace",
      status: "ready",
      options: [
        {
          label: newDraft.worktreePath ? "Current worktree" : "Current checkout",
          description: newDraft.worktreePath
            ? "Reuse the selected existing worktree."
            : "Run in the project's current checkout.",
          value: "current",
        },
        {
          label: "New worktree",
          description: `Create an isolated worktree from ${newDraft.branch ?? "the selected base"}.`,
          value: "new-worktree",
        },
      ],
      index: newDraft.workspaceMode === "current" ? 0 : 1,
    });
  };

  /**
   * The new thread's project picker: this machine's projects, searchable, and "Add
   * project" last while nothing is typed. Moving the draft lets go of its branch and
   * worktree (they were the old project's) and keeps how it will work.
   */
  const openProjectPicker = () => {
    if (!newDraft || switchPending || toggles("choice")) return;
    const list = projectOptions();
    relistProjects = pick({
      title: "project",
      searchable: true,
      projects: true,
      noMatchText: "No matching projects.",
      options: list,
      ...(options.addProject
        ? { trailing: { label: "Add project", description: "", value: ADD_PROJECT } }
        : {}),
      index: Math.max(
        0,
        list.findIndex((project) => project.value === newDraft?.projectId),
      ),
      onChoose: (value) => {
        if (value === ADD_PROJECT) options.addProject?.();
        else setDraftProject(value);
      },
    });
  };

  /** Lists the projects anew in the picker `openProjectPicker` opened, while it is open. */
  let relistProjects: PickUpdate = () => {};
  const projectOptions = () => {
    const { pickable, pinned } = organizeProjects(projects());
    return pickable.map((project) => ({
      label: project.title,
      description: `${pinned.has(project.id) ? "Pinned · " : ""}${project.workspaceRoot}`,
      value: project.id,
    }));
  };
  /** The projects changed under an open picker of them: the highlight stays on its row. */
  const projectsChanged = () => {
    if (picker?.request?.projects) relistProjects({ options: projectOptions() });
    if (picker?.kind !== "project-scope") return;
    const under = picker.options[picker.index]?.value;
    const listed = projectScopeOptions();
    const kept = listed.findIndex((option) => option.value === under);
    picker = { ...picker, options: listed, index: Math.max(0, kept) };
  };

  const moveDraft = (draft: NewDraft, project: TuiProjectShell) => {
    newDraft = {
      ...draft,
      projectId: project.id,
      branch: null,
      worktreePath: null,
      contextWorktreePath: null,
      refs: [],
      refsStatus: "loading",
      plainFolder: false,
      modeBeforePlain: undefined,
      cloning: false,
      workspaceChosen: false,
      checkout: undefined,
      providersThere: project.machineId ? null : undefined,
    };
    stopFollowingClone();
    client.viewProject(project.id);
    askProviders(draft.draftId, project);
    void loadRefs(draft.draftId, project.id, project.workspaceRoot);
  };

  const setDraftProject = (projectId: string) => {
    const draft = newDraft;
    const project = projects().find((candidate) => candidate.id === projectId);
    if (!draft || !project || switchPending) return;
    if (draft.projectId !== projectId) moveDraft(draft, project);
    store.setStatus(`Project → ${project.title}`, "success");
    publish();
    options.onDraftChange?.();
  };

  /** The projects as last listed: what tells which project a removed one was a checkout of. */
  let listedProjects: ReadonlyArray<TuiProjectShell> = [];
  /**
   * The open draft's project was removed: the draft goes on in another checkout of it, one
   * that is not archived if there is one, and closes when that was the last.
   */
  const leaveRemovedProject = () => {
    // Before the first list arrives nothing is known to be gone.
    if (!store.getState().shell) return;
    const before = listedProjects;
    const now = projects();
    listedProjects = now;
    const draft = newDraft;
    if (!draft?.projectId || now.some((project) => project.id === draft.projectId)) return;
    const gone = before.find((project) => project.id === draft.projectId);
    const others = gone ? checkoutsOf(now, gone) : [];
    const next = others.find((project) => !project.archivedAt) ?? others[0];
    // One already sent has its project: the MC's answer says what became of it.
    if (!next || draft.sending) return closeNewThread();
    // A branch switch in the removed checkout has nothing left to answer.
    switchToken += 1;
    switchPending = false;
    if (picker && ["workspace", "branch"].includes(picker.kind)) closePicker();
    moveDraft(draft, next);
    store.setStatus(
      `Draft moved to ${projectLabel(next)}: ${projectLabel(gone!)} is gone.`,
      "info",
    );
    options.onDraftChange?.();
  };

  const branchOptions = (refs: ReadonlyArray<VcsRef>) =>
    refs.map((ref) => {
      const badges = [
        ref.current ? "current" : null,
        ref.isDefault ? "default" : null,
        ref.worktreePath ? "worktree" : null,
        ref.isRemote ? "remote" : null,
      ].filter((badge): badge is string => badge !== null);
      return {
        label: ref.name,
        description: badges.length > 0 ? badges.join(" · ") : "local branch",
        value: ref.name,
      };
    });

  const openBranchPicker = () => {
    const page = openPage();
    if (page) {
      openKindPicker(page);
      return;
    }
    if (!newDraft || newDraft.plainFolder) return;
    if (toggles("branch")) return;
    const refs = newDraft.refs;
    const options = branchOptions(refs);
    const title = newDraft.workspaceMode === "new-worktree" ? "base branch" : "branch";
    const index = Math.max(
      0,
      refs.findIndex((ref) => ref.name === newDraft!.branch),
    );
    openPicker({
      kind: "branch",
      title,
      status: refs.length > 0 ? "ready" : "empty",
      options,
      index,
      request: { title, options, index, searchable: true, onChoose: selectBranch },
    });
  };

  /** The thread list's project row: every project, or all of them. */
  const openProjectScopePicker = () => {
    if (toggles("project-scope")) return;
    const options = projectScopeOptions();
    openPicker({
      kind: "project-scope",
      title: "project",
      status: "ready",
      options,
      index: Math.max(
        0,
        options.findIndex((option) => option.checked),
      ),
    });
  };
  const projectScopeOptions = (): SelectOption[] => {
    const scope = store.getState().projectScopeIds;
    const { pickable, pinned } = organizeProjects(projects());
    return [
      {
        label: "All projects",
        description: "Show threads from every project.",
        value: ALL_PROJECTS,
        checked: scope.length === 0,
      },
      ...projectScopes(pickable).map(({ label, ids, checkouts }) => ({
        label,
        description: `${pinned.has(ids[0]!) ? "Pinned · " : ""}${
          checkouts.length > 1
            ? `On ${machinesOf(checkouts).join(", ")}`
            : checkouts[0]!.workspaceRoot
        }`,
        value: ids.join(SCOPE_IDS),
        checked: ids.every((id) => scope.includes(id)),
      })),
    ];
  };
  /** The projects a line of the filter stands for: every checkout of one on several machines. */
  const scopeOf = (value: string) => (value === ALL_PROJECTS ? [] : value.split(SCOPE_IDS));
  /** Adds the highlighted project to the filter, or takes it out; the picker stays open. */
  const toggleProjectScope = (): boolean => {
    const value = picker?.kind === "project-scope" && picker.options[picker.index]?.value;
    if (!picker || !value) return false;
    const scope = store.getState().projectScopeIds;
    const ids = scopeOf(value);
    const others = scope.filter((id) => !ids.includes(id));
    const chosen = ids.every((id) => scope.includes(id));
    setProjectScope(value === ALL_PROJECTS ? [] : chosen ? others : [...others, ...ids]);
    picker = { ...picker, options: projectScopeOptions() };
    publish();
    return true;
  };

  /** Where a page's ask runs: this MC's projects. */
  const openPageProjectPicker = (page: ComposerPage) => {
    const list = page.projects().filter((project) => !project.archived);
    if (list.length === 0) {
      store.setStatus("This machine has no project for an agent to run in.", "info");
      return;
    }
    pick({
      title: "ask runs in",
      options: list.map((project) => ({ label: project.title, value: project.id })),
      index: Math.max(
        0,
        list.findIndex((project) => project.id === pageProjectId(page)),
      ),
      onChoose: (projectId) => {
        choosePage(page, { projectId });
        const title = list.find((project) => project.id === projectId)?.title ?? projectId;
        store.setStatus(`An ask runs in ${title}.`, "success");
        publish();
      },
    });
  };

  /** "/" on a page: the kinds of block, and "Visualize". The "/" is not kept as words. */
  const openKindPicker = (page: ComposerPage) =>
    pick({
      title: "kind of block",
      searchable: true,
      options: page.kinds,
      onChoose: (value) => {
        const start = page.chooseKind(value);
        setDraft(page.key, (draft) => {
          const rest = draft.text === "/" ? "" : draft.text;
          return { ...draft, text: start === null || rest.startsWith(start) ? rest : start + rest };
        });
        options.onTextCompleted?.(draftFor(page.key).text);
      },
    });

  const setProjectScope = (projectIds: ReadonlyArray<string>) => {
    store.setProjectScope(projectIds);
    const titles = scopeNames(projects(), projectIds);
    store.setStatus(
      titles.length === 0 ? "Showing all projects." : `Project → ${titles.join(", ")}`,
      "success",
    );
  };

  // ── Controls ─────────────────────────────────────────────────────────────

  const setModel = (instanceId: string, model: string) => {
    const option = offeredModels().find(
      (candidate) => candidate.instanceId === instanceId && candidate.model === model,
    );
    if (!option) return;
    // Options belong to the model they were picked with: this model's own come back.
    const kept = keptFor(instanceId, model);
    const selection = kept
      ? (resolveModelSelection(
          modelOptions,
          createModelSelection(option.instanceId, model, kept),
        ) ?? modelSelectionForOption(option))
      : modelSelectionForOption(option);
    const page = openPage();
    if (newDraft) {
      if (!runsThere(newDraft, selection)) {
        store.setStatus(`${newProject()?.title}'s machine cannot run ${option.label}.`, "warning");
        return;
      }
      newDraft = { ...newDraft, pickedModel: selection };
    } else if (page) choosePage(page, { modelSelection: selection });
    else {
      const detail = selectedDetail();
      if (!detail) return;
      // Some providers keep the model a conversation started with (the web's
      // getStartedThreadModelChangeBlockReason): say so instead of failing the turn.
      const current = threadModel(detail);
      const started = detail.messages.length > 0 || detail.latestTurn !== null;
      const changes =
        current !== null && (current.instanceId !== instanceId || current.model !== model);
      const locked = (candidate: ModelSelection | null) =>
        candidate !== null &&
        modelOptions.some(
          (entry) =>
            entry.instanceId === candidate.instanceId &&
            entry.requiresNewThreadForModelChange === true,
        );
      if (started && changes && (locked(current) || locked(selection))) {
        store.setStatus(
          `Start a new thread${newThreadKey()} to use ${option.label}: ${option.providerLabel} cannot change models once a conversation has started.`,
          "warning",
        );
        return;
      }
      pickOnThread(detail, selection);
    }
    store.setStatus(`Model → ${option.model} ${whenPickRuns(selection)}`, "success");
    publish();
  };

  /**
   * When a pick on the open thread takes effect, for its status. Saved during a running
   * Claude turn on the same account, the MC hands it to the turn (`apply_selection`),
   * which switches when its session can take it live; every other runtime, and a draft
   * or page, starts the next turn with it.
   */
  const whenPickRuns = (selection: ModelSelection): string => {
    const detail = newDraft || openPage() ? null : selectedDetail();
    const live =
      detail !== null &&
      detail.selectionRevision !== undefined &&
      isWorking(detail) &&
      detail.modelSelection.instanceId === selection.instanceId &&
      providers.find((provider) => provider.instanceId === selection.instanceId)?.driver ===
        "claudeAgent";
    return live ? "(now if Claude can switch live, else next turn)" : "(next turn)";
  };

  const setOption = (id: string, value: string | boolean) => {
    const selection = activeModel();
    if (!selection) {
      store.setStatus("Select a model first.", "info");
      return;
    }
    const next = withModelSelectionOption(selection, id, value);
    keepOptions(next);
    const page = openPage();
    if (newDraft) newDraft = { ...newDraft, pickedModel: next };
    else if (page) choosePage(page, { modelSelection: next });
    else {
      const detail = selectedDetail();
      if (!detail) return;
      pickOnThread(detail, next);
    }
    const trait = modelOptionStates(modelOptions, selection).find((option) => option.id === id);
    const reasoning = reasoningChoicesForSelection(modelOptions, selection)?.descriptorId === id;
    const chosen =
      typeof value === "boolean"
        ? value
          ? "on"
          : "off"
        : (trait?.choices.find((choice) => choice.id === value)?.label ?? value);
    store.setStatus(
      `${reasoning ? "Effort" : (trait?.label ?? "Effort")} → ${chosen} ${whenPickRuns(next)}`,
      "success",
    );
    publish();
  };

  /**
   * The effort one level up or down without opening its picker
   * (composer.increaseEffort / decreaseEffort). It stands down while
   * something else owns the composer: an approval or a question waiting, no
   * ready provider, or the prompt's own ultrathink. The TUI has no editing of
   * queued messages, so that case of the desktop's never arises here.
   */
  const stepEffort = (direction: 1 | -1) => {
    const selection = activeModel();
    if (!selection) return;
    // Ready: the MC lists its models, its last check did not fail and its
    // config has nothing to fix first.
    if (!modelOptions.some((option) => option.instanceId === selection.instanceId)) return;
    const provider = providers.find((entry) => entry.instanceId === selection.instanceId);
    if (provider?.status === "error" || provider?.status === "disabled") return;
    if (providerNotice(selection) !== null) return;
    const detail = newDraft || openPage() ? null : selectedDetail();
    if (
      detail &&
      (derivePendingApprovals(detail.activities).length > 0 ||
        derivePendingUserInputs(detail.activities).length > 0)
    ) {
      return;
    }
    const key = target();
    const typed = promptEffort(modelOptions, selection, draftFor(key).text);
    if (typed?.locked) return;
    // The "Ultrathink:" prefix sits above the top level: the step leaves it from
    // there and takes the prefix off, not from the level saved underneath.
    const next = steppedEffort(modelOptions, selection, direction, typed !== null);
    if (!next) return;
    if (typed) setDraft(key, (draft) => ({ ...draft, text: withoutUltrathinkPrefix(draft.text) }));
    setOption(next.descriptorId, next.value);
  };

  /**
   * Every option of the selected model in one list: a switch flips when
   * chosen, a choice opens its values. The compact footer has no room for the
   * controls themselves, so its effort chord opens this instead.
   */
  const openOptionsPicker = () => {
    const selection = activeModel();
    if ((!newDraft && !openPage() && !selectedDetail()) || !selection) {
      store.setStatus("Select a model first.", "info");
      return;
    }
    const traits = modelOptionStates(modelOptions, selection);
    if (traits.length === 0) {
      store.setStatus("This model has no options.", "info");
      return;
    }
    // Fast mode not chosen is off; whether a model thinks is then the model's own default.
    const shown = (trait: ModelOptionState) =>
      trait.type === "boolean"
        ? trait.value === true
          ? "on"
          : trait.value === null && trait.id === "thinking"
            ? "default"
            : "off"
        : (trait.choices.find((choice) => choice.id === trait.value)?.label ?? "—");
    pick({
      title: "options",
      options: traits.map((trait) => ({
        label: `${trait.label}: ${shown(trait)}`,
        description: trait.type === "boolean" ? "Enter switches it." : "Enter picks a value.",
        value: trait.id,
      })),
      onChoose: (id) => {
        const trait = traits.find((candidate) => candidate.id === id);
        if (!trait) return;
        if (trait.type === "boolean") {
          setOption(trait.id, trait.value !== true);
          return;
        }
        pick({
          title: trait.label.toLowerCase(),
          options: trait.choices.map((choice) => ({
            label: choice.label,
            ...(choice.description ? { description: choice.description } : {}),
            value: choice.id,
          })),
          index: Math.max(
            0,
            trait.choices.findIndex((choice) => choice.id === trait.value),
          ),
          onChoose: (choice) => setOption(trait.id, choice),
        });
      },
    });
  };

  const setRuntimeMode = (mode: RuntimeMode) => {
    if (!RUNTIME_MODES.includes(mode)) return;
    const page = openPage();
    if (newDraft || page) {
      if (newDraft) newDraft = { ...newDraft, pickedRuntime: mode };
      else choosePage(page!, { runtimeMode: mode });
      store.setStatus(`Access → ${runtimeModeLabel(mode)}`, "success");
      publish();
      return;
    }
    const detail = selectedDetail();
    // A pick back to the thread's mode still goes while another is on its way.
    if (!detail || (detail.runtimeMode === mode && !ownModePending(detail.id))) return;
    if (resumeUnderWay(detail.id)) return;
    const change = ownModeSent(detail);
    void track(
      client.setRuntimeMode(detail.id, mode).then(
        (revision) => ownModeAnswered(detail.id, change, revision),
        (error) => {
          failedModes.set(detail.id, { reason: errorText(error) });
          ownModeAnswered(detail.id, change, null);
          store.setStatus(`access change failed: ${String(error)}`, "error");
        },
      ),
    );
    store.setStatus(`Access → ${runtimeModeLabel(mode)}`, "success");
  };

  const setInteractionMode = (next: ProviderInteractionMode) => {
    const page = openPage();
    if (newDraft || page) {
      if (newDraft) newDraft = { ...newDraft, interactionMode: next };
      else choosePage(page!, { interactionMode: next });
      store.setStatus(next === "plan" ? "Plan mode." : "Build mode.", "success");
      publish();
      return;
    }
    const detail = selectedDetail();
    if (!detail) return;
    const threadId = detail.id;
    if (threadInteraction(detail) === next) {
      store.setStatus(next === "plan" ? "Plan mode." : "Build mode.", "success");
      return;
    }
    if (resumeUnderWay(threadId)) return;
    interactionOverrides.set(threadId, next);
    store.setStatus(next === "plan" ? "Plan mode." : "Build mode.", "success");
    publish();
    const change = ownModeSent(detail);
    void track(
      client.setInteractionMode(threadId, next).then(
        (revision) => ownModeAnswered(threadId, change, revision),
        (error) => {
          failedModes.set(threadId, { reason: errorText(error) });
          ownModeAnswered(threadId, change, null);
          if (interactionOverrides.get(threadId) === next) interactionOverrides.delete(threadId);
          store.setStatus(`mode change failed: ${String(error)}`, "error");
          publish();
        },
      ),
    );
  };

  const toggleInteractionMode = () => {
    const page = openPage();
    const current = newDraft
      ? newDraft.interactionMode
      : page
        ? pageInteraction(page)
        : (() => {
            const detail = selectedDetail();
            return detail ? threadInteraction(detail) : null;
          })();
    if (current === null) return;
    setInteractionMode(current === "plan" ? "default" : "plan");
  };

  const setWorkspaceMode = (mode: NewThreadWorkspaceMode) => {
    if (!newDraft || newDraft.plainFolder || switchPending) return;
    let branch = newDraft.branch;
    // Back on "current", the thread's own worktree (if any) is the workspace again.
    const worktreePath = mode === "new-worktree" ? null : newDraft.contextWorktreePath;
    if (mode === "current") {
      const project = newProject();
      const currentRef = worktreePath
        ? newDraft.refs.find((ref) => ref.worktreePath === worktreePath)
        : newDraft.refs.find(
            (ref) => ref.current || (!!project && ref.worktreePath === project.workspaceRoot),
          );
      if (currentRef) branch = currentRef.name;
    } else if (settings.newWorktreesStartFromOrigin) {
      // A new worktree from origin starts on the default branch, as the MC will base it.
      branch = resolveInitialBranch(newDraft.refs, null, true) ?? branch;
    }
    newDraft = {
      ...newDraft,
      workspaceMode: mode,
      branch,
      worktreePath,
      workspaceChosen: true,
      tied: true,
    };
    store.setStatus(
      mode === "new-worktree" ? "Workspace → New worktree" : "Workspace → Current checkout",
      "success",
    );
    publish();
  };

  const selectBranch = (name: string) => {
    const draft = newDraft;
    const project = newProject();
    if (!draft || draft.plainFolder || !project || switchPending) return;
    const ref = draft.refs.find((candidate) => candidate.name === name);
    if (!ref) return;
    const selection = resolveNewThreadBranchSelection({
      workspaceMode: draft.workspaceMode,
      projectCwd: project.workspaceRoot,
      currentWorktreePath: draft.worktreePath,
      ref,
    });
    if (selection.kind === "select-base") {
      newDraft = { ...draft, branch: selection.branch, tied: true };
      store.setStatus(`Worktree base → ${selection.branch}`, "success");
      publish();
      return;
    }
    if (selection.kind === "reuse-worktree") {
      newDraft = {
        ...draft,
        branch: selection.branch,
        worktreePath: selection.worktreePath,
        tied: true,
      };
      store.setStatus(`Workspace → ${selection.branch}`, "success");
      publish();
      return;
    }
    switchPending = true;
    const token = ++switchToken;
    store.setStatus(`Switching checkout to ${ref.name}…`, "busy");
    publish();
    void track(
      client
        .switchRef(selection.checkoutCwd, ref.name)
        .then(
          (result) => {
            if (switchToken !== token || !newDraft) return;
            const branch = result.refName ?? selection.branch;
            newDraft = { ...newDraft, branch, worktreePath: selection.worktreePath, tied: true };
            store.setStatus(`Branch → ${branch}`, "success");
          },
          (error) => {
            if (switchToken !== token) return;
            store.setStatus(`branch switch failed: ${String(error)}`, "error");
          },
        )
        .finally(() => {
          if (switchToken !== token) return;
          switchPending = false;
          publish();
        }),
    );
  };

  // ── New-thread drafts ────────────────────────────────────────────────────

  /** A draft taken for a plain folder's, back in the workspace it asked for. */
  const asRepository = (draft: NewDraft) => ({
    plainFolder: false,
    workspaceMode: draft.modeBeforePlain ?? draft.workspaceMode,
    modeBeforePlain: undefined,
  });

  let stopClone: (() => void) | null = null;
  const stopFollowingClone = () => {
    stopClone?.();
    stopClone = null;
  };

  /**
   * Reads the draft's branches again when the MC finishes cloning its project, so a draft
   * opened meanwhile keeps the workspace asked for and starts from the branch the clone found.
   */
  const followClone = (draftId: string, projectId: string, cwd: string) => {
    if (stopClone) return;
    let phase: string | undefined;
    stopClone = client.subscribeProjectClones(cwd, (clones) => {
      if (newDraft?.draftId !== draftId || newDraft.projectId !== projectId) return;
      const next = clones.find((clone) => clone.projectId === projectId)?.phase;
      if (next === phase) return;
      phase = next;
      if (next === "running") {
        // What a load begun before this clone finds says nothing about it.
        refsLoad += 1;
        newDraft = {
          ...newDraft,
          ...asRepository(newDraft),
          cloning: true,
          refsStatus: "loading",
        };
        publish();
      } else if (next !== undefined) {
        void loadRefs(draftId, projectId, cwd);
      }
    });
  };

  /** The refs load whose answer the draft waits for; an earlier one's is out of date. */
  let refsLoad = 0;
  /** Stops following the draft's refs over reconnections. */
  let stopFollowingRefs = () => {};

  // A draft can move to another project (draftId stays), so a load belongs to a draft
  // only while the draft is still in the project it asked for.
  const loadRefs = (draftId: string, projectId: string, cwd: string) => {
    const load = ++refsLoad;
    const take = (result: VcsListRefsResult) => {
      if (load !== refsLoad || newDraft?.draftId !== draftId || newDraft.projectId !== projectId)
        return;
      newDraft = { ...newDraft, cloning: false };
      // A clone writes its branches before it checks one out.
      if (!result.refs.some((ref) => ref.current)) followClone(draftId, projectId, cwd);
      if (newDraft.cloning) return;
      if (!result.isRepo) {
        // A plain folder has no branch to base a worktree on: the thread works in the folder,
        // whatever the last thread or a saved draft asked for.
        newDraft = {
          ...newDraft,
          plainFolder: true,
          modeBeforePlain: newDraft.modeBeforePlain ?? newDraft.workspaceMode,
          workspaceMode: "current",
          branch: null,
          worktreePath: null,
          contextWorktreePath: null,
          refs: [],
          refsStatus: "empty",
        };
        if (picker && ["workspace", "branch"].includes(picker.kind)) closePicker();
        publish();
        return;
      }
      newDraft = { ...newDraft, ...asRepository(newDraft) };
      newDraft = {
        ...newDraft,
        refs: result.refs,
        refsStatus: result.refs.length > 0 ? "ready" : "empty",
        branch:
          newDraft.checkout && newDraft.branch === newDraft.checkout.branch
            ? newDraft.branch
            : resolveInitialBranch(
                result.refs,
                newDraft.branch,
                newDraft.workspaceMode === "new-worktree" && settings.newWorktreesStartFromOrigin,
              ),
      };
      updatePicker("branch", (current) => {
        const chosen = current.options[current.index]?.value;
        const request = { ...current.request!, options: branchOptions(result.refs) };
        const options = narrow(request, current.query ?? "");
        const index = options.findIndex((option) => option.value === chosen);
        return {
          ...current,
          request,
          status: options.length > 0 ? "ready" : "empty",
          options,
          index: Math.max(0, index),
        };
      });
      publish();
    };
    stopFollowingRefs();
    stopFollowingRefs = client.followRefs(cwd, take);
    return track(
      client.listRefs(cwd).then(take, () => {
        if (load !== refsLoad || newDraft?.draftId !== draftId || newDraft.projectId !== projectId)
          return;
        newDraft = { ...newDraft, cloning: false, refsStatus: "error" };
        publish();
      }),
    );
  };

  /** The workspace of a draft opened on a checked out pull request. */
  const onCheckout = (checkout: DraftCheckout) => ({
    checkout,
    workspaceMode: "current" as const,
    branch: checkout.branch,
    worktreePath: checkout.worktreePath,
    contextWorktreePath: checkout.worktreePath,
    workspaceChosen: true,
    tied: true,
  });

  /**
   * A draft starts in the payload's project, else the selected project or
   * thread's, else the thread list's scope, inheriting the selected thread's
   * workspace (port of ChatView's `openNewThread`). The payload's `checkout` is where it
   * works instead; a draft already open moves there with what is typed in it.
   */
  const openNewThread = (payload: unknown, content?: Draft) => {
    const checkout = field(payload, "checkout") as DraftCheckout | undefined;
    // One that is already sent goes on being made behind the fresh one.
    if (newDraft && !newDraft.sending) {
      const key = field(payload, "projectKey");
      const projectId = typeof key === "string" ? idFromKey(key) : null;
      if (projectId !== null) setDraftProject(projectId);
      if (checkout && newDraft.projectId === projectId)
        newDraft = { ...newDraft, ...onCheckout(checkout) };
      publish();
      return;
    }
    // The last one left is opened again, unless the user asks for another project.
    const wanted = field(payload, "projectKey");
    const left = waiting.findLast(
      ({ draft }) => typeof wanted !== "string" || draft.projectId === idFromKey(wanted),
    );
    if (left && !checkout && !content) return openWaiting(left);
    const current = store.getState();
    const selection = current.selection;
    const detail = selection?.kind === "thread" ? selectedDetail() : null;
    const thread =
      detail ??
      (selection?.kind === "thread"
        ? (current.shell?.threads.find((candidate) => candidate.id === selection.id) ?? null)
        : null);
    const key = field(payload, "projectKey");
    const selectedProjectId =
      typeof key === "string"
        ? idFromKey(key)
        : selection?.kind === "project"
          ? selection.id
          : (thread?.projectId ?? current.projectScopeIds[0] ?? null);
    // An archived project still takes a thread the user starts in it, never by default.
    const { pickable, archived } = organizeProjects(projects());
    const list = [...pickable, ...archived.filter(({ id }) => id === selectedProjectId)];
    const target = list.find((candidate) => candidate.id === selectedProjectId);
    // Null means inherit: the project's own default, then the server's, then
    // the checkout's hal-c2.json (read below), then local.
    const savedMode =
      envMode(target?.defaultThreadEnvMode) ?? envMode(settings.defaultThreadEnvMode);
    const contextFor = (defaultEnvironmentMode: "local" | "worktree") =>
      resolveNewThreadContext({
        projects: list,
        selectedProjectId,
        thread,
        defaultEnvironmentMode,
      });
    const context = contextFor(savedMode ?? "local");
    const project = list[context.projectIndex] ?? null;
    const carriedModel = thread
      ? (modelOverrides.get(thread.id)?.selection ?? thread.modelSelection)
      : null;
    draftCount += 1;
    stopFollowingClone();
    newDraft = {
      draftId: `draft-${draftCount}`,
      originKey: selectionKey(selection),
      projectId: project?.id ?? null,
      carriedModel,
      ...(project?.machineId && { providersThere: null }),
      interactionMode: "default",
      workspaceMode: context.workspaceMode,
      branch: context.branch,
      worktreePath: context.worktreePath,
      contextWorktreePath: context.worktreePath,
      refs: [],
      refsStatus: project ? "loading" : "empty",
      tied: false,
      ...(checkout && onCheckout(checkout)),
    };
    if (content) drafts.set(NEW_TARGET, content);
    else drafts.delete(NEW_TARGET);
    closePicker();
    options.setMode("newThread");
    publish();
    options.onDraftChange?.();
    // Its branches and files are this project's machine's, whatever thread was open before.
    client.viewProject(project?.id ?? null);
    if (project) askProviders(newDraft.draftId, project);
    if (project) void loadRefs(newDraft.draftId, project.id, project.workspaceRoot);
    if (project && savedMode === null) {
      const draftId = newDraft.draftId;
      const projectId = project.id;
      void track(
        readProjectFile(client.readFile, project.workspaceRoot).then((file) => {
          const mode = envMode(file?.defaultThreadEnvMode);
          if (mode === null || newDraft?.draftId !== draftId || newDraft.workspaceChosen) return;
          // The draft moved to another project: this file is not its hal-c2.json.
          if (newDraft.projectId !== projectId || newDraft.plainFolder) return;
          const next = contextFor(mode);
          newDraft = {
            ...newDraft,
            workspaceMode: next.workspaceMode,
            branch: newDraft.branch ?? next.branch,
            worktreePath: next.worktreePath,
            contextWorktreePath: next.worktreePath,
          };
          publish();
        }),
      );
    }
  };

  /** The open draft makes room: what it holds waits in the thread list. */
  const setAside = () => {
    const content = drafts.get(NEW_TARGET);
    // One already sent comes back by itself if it fails.
    if (newDraft && !newDraft.sending && content)
      waiting = [...waiting, { draft: newDraft, content }];
  };

  const openWaiting = (next: WaitingDraft | undefined) => {
    if (!next) return;
    if (switchPending) {
      store.setStatus("Wait for the branch switch to finish.", "info");
      return;
    }
    if (newDraft && !newDraft.sending && waitsForImage("Open it")) return;
    setAside();
    waiting = waiting.filter((entry) => entry !== next);
    closePicker();
    stopFollowingClone();
    newDraft = null;
    // Its project was removed meanwhile: the text goes on where a new thread would.
    if (!projects().some(({ id }) => id === next.draft.projectId)) {
      openNewThread({}, next.content);
      return;
    }
    newDraft = next.draft;
    drafts.set(NEW_TARGET, next.content);
    options.setMode("newThread");
    resumeNewThread(selectionKey(store.getState().selection));
    publish();
  };

  /** The user goes elsewhere: the draft closes, and waits if it holds anything. */
  const leaveNewThread = () => {
    setAside();
    closeNewThread();
  };

  const closeNewThread = () => {
    if (!newDraft) return;
    newDraft = null;
    stopFollowingClone();
    stopFollowingRefs();
    client.viewProject(null);
    switchToken += 1;
    switchPending = false;
    drafts.delete(NEW_TARGET);
    if (picker && ["workspace", "branch"].includes(picker.kind)) closePicker();
    if (options.mode() === "newThread") options.setMode("compose");
    publish();
    options.onDraftChange?.();
  };

  const submitNewThread = () => {
    const draft = newDraft;
    if (!draft) return;
    if (draft.sending) return stillSending();
    if (switchPending) {
      store.setStatus("Wait for the branch switch to finish.", "info");
      return;
    }
    const project = newProject();
    if (draft.cloning) {
      store.setStatus(`Not sent: ${project?.title} is still being cloned.`, "info");
      return;
    }
    if (draft.pickedModel && draft.providersThere === null) {
      store.setStatus(stillAsking(project), "info");
      return;
    }
    if (project && draft.pickedModel && draft.providersThere === "unasked") {
      newDraft = { ...draft, providersThere: null };
      askProviders(draft.draftId, project);
      store.setStatus(
        `Not sent: ${project.title}'s machine did not say what it can run. Asking it again.`,
        "error",
      );
      publish();
      return;
    }
    const sent = draftFor(NEW_TARGET);
    const { text, images, files = [] } = sent;
    const typed = text.trim();
    const { context, ...referencing } = messageOf(
      { ...EMPTY_DRAFT, contexts: sent.contexts ?? [] },
      [],
      promptMachine(),
    );
    const message = [typed, referencing.text].filter(Boolean).join("\n\n");
    const modelSelection = newModel();
    const invalid = validateNewThread({
      hasProject: !!project,
      message,
      hasAttachments: images.length + files.length > 0,
      hasModelSelection: !!modelSelection,
      workspaceMode: draft.workspaceMode,
      branch: draft.branch,
    });
    if (invalid) {
      store.setStatus(newThreadValidationMessage(invalid), "warning");
      return;
    }
    if (!project || !modelSelection) return;
    // Everything the request says is settled now: while the thread is placed, the
    // user may open another draft or change a setting.
    const atSubmit = settings;
    const runtimeMode = draftRuntime(draft);
    // Asked again under it after a lost connection, the MC answers with the thread it made;
    // the thread list knows by it that the draft has become a thread.
    const threadId = draft.checkout?.threadId ?? NodeCrypto.randomUUID();
    newDraft = { ...draft, sending: true, threadId };
    if (files.length === 0) creating += 1;
    // The user may have started another draft since: this one's answer leaves it alone.
    const stillShown = () => newDraft?.draftId === draft.draftId;
    store.setStatus("Creating thread and starting its first turn…", "busy");
    publish();
    const createWorktree = draft.workspaceMode === "new-worktree";
    // A draft the user tied to this machine, or that inherited a worktree or references a
    // thread here, starts here.
    // Its files are uploaded to the MC of the project it was written for.
    const placing =
      draft.tied || draft.worktreePath !== null || context || files.length > 0
        ? Promise.resolve(project)
        : placeNewThread({
            projects: projects(),
            machines: store.getState().shell?.machines,
            project,
            instanceId: modelSelection.instanceId,
            place: client.placeThread,
          });
    const ids =
      files.length > 0
        ? { messageId: NodeCrypto.randomUUID(), commandId: NodeCrypto.randomUUID() }
        : undefined;
    const input = (placed: typeof project): SentThread["input"] => {
      const elsewhere = placed.id !== project.id;
      // Placed in another checkout, the thread gets no more access than either allows.
      const there = elsewhere ? newThreadRuntime(placed.id, placed, atSubmit) : runtimeMode;
      return {
        threadId: threadId as ThreadId,
        ids,
        projectId: placed.id,
        projectCwd: placed.workspaceRoot,
        title:
          typed.length > 0
            ? truncate(typed)
            : (files[0]?.name ?? sent.contexts?.[0]?.label ?? "Image attachment"),
        modelSelection,
        firstMessage: message,
        ...(context ? { context } : {}),
        runtimeMode:
          RUNTIME_MODES.indexOf(there) < RUNTIME_MODES.indexOf(runtimeMode) ? there : runtimeMode,
        interactionMode: draft.interactionMode,
        // The branch this machine's checkout is on says nothing of another's;
        // a new worktree's base branch is the repository's on either.
        branch: elsewhere && !createWorktree ? null : draft.branch,
        worktreePath: createWorktree ? null : draft.worktreePath,
        createWorktree,
        startFromOrigin: createWorktree && atSubmit.newWorktreesStartFromOrigin,
      };
    };
    const create = async () => {
      const placed = await placing;
      const threadId = await client.createThread({
        ...input(placed),
        attachments: images.map((image) => image.upload),
      });
      return { threadId, placed, elsewhere: placed.id !== project.id };
    };
    /** The draft stays in the prompt while its files upload; Esc takes it back (`escape`). */
    const withFiles = async () => {
      const { promise, resolve, reject } = Promise.withResolvers<ThreadId>();
      uploads.hold();
      uploads.send(
        threadMessage(
          {
            kind: "thread",
            ids: ids!,
            draft,
            content: contentOf(sent),
            input: input(project),
            asked: false,
          },
          resolve,
          (reason) => reject(reason === null ? null : new Error(reason)),
        ),
      );
      return { threadId: await promise, placed: project, elsewhere: false };
    };
    void track(
      (files.length > 0 ? withFiles() : create()).then(
        ({ threadId, placed, elsewhere }) => {
          if (files.length === 0) creating -= 1;
          rememberModel(modelSelection);
          if (!stillShown()) {
            store.setStatus("Thread created.", "success");
            publish();
            return;
          }
          closeNewThread();
          store.followProject(placed.id);
          store.openMade(threadId);
          store.setStatus(
            elsewhere && placed.machine
              ? `Thread created on ${placed.machine}.`
              : "Thread created.",
            "success",
          );
          publish();
        },
        (error) => {
          if (files.length === 0) creating -= 1;
          let kept = "";
          if (stillShown()) {
            newDraft = { ...newDraft!, sending: false };
          } else kept = giveNewThread(draft, sent);
          if (error === null) store.setStatus(`Taken back.${kept}`, "info");
          else store.setStatus(`create failed: ${errorText(error)}${kept}`, "error");
          publish();
        },
      ),
    );
  };
  /**
   * Gives a first message back to its own draft, which is not the open one any more; what to
   * add to the status about it.
   */
  const giveNewThread = (draft: NewDraft, content: DraftContent): string => {
    waiting = [...waiting, { draft: { ...draft, sending: false }, content }];
    options.onDraftChange?.();
    return " (Its draft is in the thread list.)";
  };
  /** Each message after Enter that `uploads` has, by its id, for `kept` to keep. */
  const onTheWay = new Map<string, SentReply | SentThread>();
  /** A first message with files, as `uploads` sends it. */
  const threadMessage = (
    sent: SentThread,
    made: (threadId: ThreadId) => void,
    refused: (reason: string | null) => void,
  ): OutgoingMessage => {
    onTheWay.set(sent.ids.messageId, sent);
    return {
      id: sent.ids.messageId,
      lane: `${NEW_TARGET}:${sent.draft.draftId}`,
      content: sent.content,
      deliver: async (uploaded) => {
        sent.asked = true;
        const threadId = await client.createThread({
          ...sent.input,
          attachments: [...sent.content.images.map((image) => image.upload), ...uploaded],
        });
        onTheWay.delete(sent.ids.messageId);
        made(threadId);
      },
      handBack: (reason) => {
        onTheWay.delete(sent.ids.messageId);
        refused(reason);
      },
    };
  };

  // ── Replies ──────────────────────────────────────────────────────────────

  /** Why the account cannot run a turn now, and what to do about it; null while it can. */
  const cannotRun = (
    selection: ModelSelection | null,
    to: "send" | "resume",
    projectId: string | null,
  ): string | null => {
    const account = providersIn(projectId).find(
      (candidate) => candidate.instanceId === selection?.instanceId,
    );
    if (!account || providerReady(account)) return null;
    const picker = keyName("composer.modelPicker.toggle");
    return `${providerName(account)} cannot run a turn now. Pick a model${picker ? ` (${picker})` : ""} to ${to}.`;
  };
  /** Says so while a resume of the thread is on its way: it goes on as it was when pressed. */
  const resumeUnderWay = (threadId: ThreadKey): boolean => {
    if (!heldFor(threadId).some((send) => send.by === "resume")) return false;
    store.setStatus("Resuming this thread. Try again once it works.", "info");
    return true;
  };

  /** The machine a thread is on, by its id in the cluster; this environment outside one. */
  const threadMachine = (threadId: string): string | null => {
    const { shell } = store.getState();
    const row = shell?.threads.find((thread) => thread.id === threadId);
    // Two machines may share a label, so the project's machine says it first.
    const project = shell?.projects.find((candidate) => candidate.id === row?.projectId);
    const id =
      project?.machineId ?? shell?.machines?.find((machine) => machine.label === row?.machine)?.id;
    const home = shell?.machines?.[0]?.id;
    // Home is named the same whether or not the environment is in a cluster (`machineOf`).
    return id === undefined || id === home ? (options.environmentId?.() ?? home ?? null) : id;
  };

  /** The machine the prompt's message goes to. */
  const promptMachine = (): string | null => {
    const page = openPage();
    if (page) return pagePlace(page);
    if (!newDraft) return threadMachine(store.getState().selection?.id ?? "");
    const project = newProject();
    return project ? machineOf(project) : null;
  };

  const machineLabel = (id: string): string => {
    const machines = store.getState().shell?.machines;
    const named =
      machines?.find((machine) => machine.id === id) ??
      (id === options.environmentId?.() ? machines?.[0] : undefined);
    return (named && oneLine(plainLines(named.label)).trim()) || "another machine";
  };

  /** What the agent gets of the referenced threads on other machines, which it reads there. */
  const elsewhereNotice = (threads: ReturnType<typeof threadsElsewhere>): string | null => {
    const [first, ...more] = threads;
    if (!first) return null;
    return more.length === 0
      ? `“${first.label}” is on ${machineLabel(first.environmentId)}: the agent gets its title and link, and reads its history there.`
      : `${threads.length} threads are on other machines: the agent gets their titles and links, and reads their history there.`;
  };

  /** The machine, unless it is this environment. */
  const awayOn = (machine: string | null): string | null => {
    const home = options.environmentId?.() ?? store.getState().shell?.machines?.[0]?.id;
    return !machine || machine === home ? null : machine;
  };

  /**
   * Why a recovered file cannot go with the message, or null: the thread moved to another
   * machine since, and no message took the file along.
   */
  const leftElsewhere = (detail: OrchestrationThread, draft: DraftContent): string | null => {
    const here = threadMachine(detail.id);
    const travelled = new Set(
      detail.messages.flatMap((message) => (message.attachments ?? []).map((file) => file.id)),
    );
    const left = (draft.stored ?? []).filter(
      ({ attachment, heldBy }) =>
        heldBy !== null && heldBy !== here && !travelled.has(attachment.id),
    );
    if (left.length === 0) return null;
    const names = left.map(({ attachment }) => printable(attachment.name)).join(", ");
    return `${names} was uploaded to another machine. Remove it, or attach it again, then send.`;
  };

  /** Each thread's send on its way: its next waits for it, since each settles its own changes. */
  const transmitting = new Map<ThreadKey, Promise<void>>();
  const movedTo = (model: ModelSelection | null, by: HeldSend["by"]) =>
    new SelectionMoved(
      model
        ? `This thread moved to ${modelButtonLabel(model)} on ${providerLabel(model)} elsewhere. Check it and ${by} again.`
        : `This thread's model changed elsewhere. Check it and ${by} again.`,
    );
  /** The thread as this client last heard of it: its row says so while it is not open. */
  const lastHeard = (detail: RunsOn): RunsOn => {
    const open = selectedDetail();
    return open?.id === detail.id ? open : (rowOf(detail.id) ?? detail);
  };
  /** A send as asked for now: with the pick, the model and the mode the thread shows. */
  const holdSend = (
    detail: RunsOn,
    by: HeldSend["by"] = "send",
    pick = modelOverrides.get(detail.id),
  ): HeldSend => {
    const held = {
      threadId: detail.id,
      by,
      pick,
      model: detail.modelSelection,
      mode: threadInteraction(detail),
      revision: detail.selectionRevision,
    };
    heldSends.add(held);
    return held;
  };
  /**
   * Refuses a message that waited without a pick once the thread's model changed elsewhere:
   * it would run on one the user did not see. The MC refuses a pick the thread moved past.
   */
  const refuseMovedModel = (held: HeldSend, detail: RunsOn) => {
    const { selectionRevision: revision, modelSelection: model } = lastHeard(detail);
    if (held.pick || revision === undefined) return;
    if ((ownChanges.get(detail.id) ?? []).some((change) => ownChangeAhead(change, revision)))
      return;
    if (!modelSelectionsEqual(model, held.model)) throw movedTo(model, held.by);
  };
  /** The message is gone, or back in its draft: the model picked since is saved. */
  const releaseSend = (held: HeldSend) => {
    heldSends.delete(held);
    savePick(held.threadId);
  };
  /** Sends a message, or a resume's prompt, to its thread; rejects with why it was not taken. */
  const transmit = (
    captured: ReplyTo,
    { text, attachments, context }: DraftMessage,
    send: {
      /** It redirects the agent: the approvals the open thread waits on are declined first. */
      readonly declines: boolean;
      readonly dispatchMode?: "queue" | "steer" | undefined;
      /** A resume, with what it holds and a last look before it goes, which throws to stop it. */
      readonly resume?: { readonly held: HeldSend; readonly check: () => void };
      /** One the user sent, under its own ids; `waited`: by `replyMessage`, which releases it. */
      readonly reply?: {
        readonly held: HeldSend;
        readonly ids: TuiSendIds;
        readonly startsOver: boolean;
        readonly history: HistoryChoice | null;
        readonly waited: boolean;
        /** It is given back when the MC does not answer in time; told of an answer after that. */
        readonly late?: (taken: boolean) => void;
      };
    },
  ): Promise<void> => {
    // Only the user's pick rides on the message: with none the turn runs on what the
    // thread runs then, and a thread whose account cannot run is never moved to another.
    const held = send.reply?.held ?? send.resume?.held ?? holdSend(captured);
    const waited = send.reply?.waited === true;
    const late = send.reply?.late;
    const inTime = <T>(answer: Promise<T>, told?: typeof late): Promise<T> =>
      late && options.after ? answerInTime(options.after, answer, told) : answer;
    const run = async () => {
      const open = selectedDetail();
      const detail = open?.id === captured.id ? open : captured;
      // An MC that keeps no selection revision takes a message's model into the thread
      // only on a steer or a provider switch, so the pick is made the thread's first, as
      // before: the thread then shows what the turn runs, and the pick is dropped.
      const noRevisions = detail.selectionRevision === undefined;
      // This client's own changes still on their way (a mode change, a pick save) go first,
      // so the message carries the pick it was submitted with against the revision their
      // replies moved the thread to. One refused meanwhile goes as it was, for the MC to
      // refuse the message too; one made meanwhile is saved after it (`heldSends`).
      let sent = held.pick;
      // The send is an own change too: a pick saved after it stands on the revision it made.
      let sendChange: OwnSelectionChange | null = null;
      const answered = (revision: number | undefined | null) => {
        if (!waited) heldSends.delete(held);
        if (sendChange) ownModeAnswered(detail.id, sendChange, revision);
        else savePick(detail.id);
      };
      try {
        if (!held.asked) {
          const declined =
            send.declines && open?.id === captured.id
              ? (options.declineApprovals?.() ?? null)
              : null;
          if (declined) await inTime(declined);
          await inTime(ownChangesSettled(detail.id));
          send.resume?.check();
          if (waited) refuseMovedModel(held, detail);
          sent = held.pick;
          if (noRevisions && sent) await inTime(client.setThreadModel(detail.id, sent.selection));
          // With no pick, one that waited names the model it was sent on, which the MC refuses
          // when the thread was given another in the meantime.
          const unpicked = waited && !sent && held.revision !== undefined;
          held.asked = [
            { ...detail, interactionMode: held.mode },
            text,
            attachments,
            unpicked ? held.model : sent?.selection,
            context,
            unpicked ? held.revision : ((sent && standingBase(sent)) ?? undefined),
            declined ? "steer" : send.dispatchMode,
            send.reply?.ids,
            send.reply?.startsOver || undefined,
            send.reply?.history === "compact" || undefined,
          ];
        }
        const [, , , selection, , base] = held.asked;
        if (!noRevisions)
          sendChange = ownModeSent({
            id: detail.id,
            selectionRevision: base ?? lastHeard(detail).selectionRevision,
          });
        options.sideChats?.sending(detail.id);
        const revision = await inTime(client.sendReply(...held.asked), late);
        answered(revision);
        if (held.by === "send") rememberModel(selection ?? threadModel(detail));
      } catch (error) {
        const stale = selectionStaleRefusal(error);
        const stands = stale !== null && standOnRefusal(detail.id, stale);
        answered(null);
        if (!stale) throw error;
        // The thread changed elsewhere first: the words stay to check, and the sent pick
        // goes unless the thread runs what the user holds by now.
        if (!stands && modelOverrides.get(detail.id)?.selection === sent?.selection)
          modelOverrides.delete(detail.id);
        throw movedTo(stale.modelSelection ?? lastHeard(detail).modelSelection, held.by);
      }
    };
    const before = transmitting.get(captured.id);
    const work = before ? before.then(run, run) : run();
    transmitting.set(captured.id, work);
    return work;
  };
  /** Whatever went wrong while a send waited (a mode change, a pick refused) still shows. */
  const sayReplySent = () => {
    const { status: said, statusKind: kind } = store.getState();
    if (kind === "warning" || kind === "error") store.setStatus(`Reply sent. ${said}`, kind);
    else store.setStatus("Reply sent.", "success");
  };

  /**
   * Sends a message that has to wait: it leaves the composer at once and shows in the
   * thread, and starts there once its files have uploaded and those before it have started.
   */
  const sendLater = (
    detail: OrchestrationThread,
    key: string,
    draft: DraftContent,
    declines: boolean,
    dispatchMode: "queue" | undefined,
    startsOver: boolean,
    history: HistoryChoice | null,
    ids: TuiSendIds,
  ) => {
    uploads.hold();
    // Its own from here on: the message after it goes on in the session it starts.
    if (startsOver) fresh.delete(key);
    keepsHistory.delete(key);
    setDraft(key, (current) => withoutSent(current, draft));
    const content = draft;
    const held = holdSend(detail);
    uploads.send(
      replyMessage({
        kind: "reply",
        ids,
        to: detail,
        key,
        content,
        held,
        declines,
        dispatchMode,
        startsOver,
        history,
      }),
    );
  };
  const sendIds = (): TuiSendIds => ({
    messageId: NodeCrypto.randomUUID(),
    commandId: NodeCrypto.randomUUID(),
  });
  /** A message to a thread, as `uploads` sends it. */
  const replyMessage = (sent: SentReply): OutgoingMessage => {
    const { ids, to, key, content, held, declines, dispatchMode, startsOver, history } = sent;
    onTheWay.set(ids.messageId, sent);
    // Asked again after a lost connection, the approvals are declined already.
    let first = true;
    const over = () => {
      onTheWay.delete(ids.messageId);
      releaseSend(held);
    };
    return {
      id: ids.messageId,
      lane: to.id,
      content,
      deliver: async (uploaded) => {
        const again = !first;
        first = false;
        store.setStatus("Sending reply…", "busy");
        await transmit(to, messageOf(content, uploaded, threadMachine(to.id)), {
          declines: declines && !again,
          dispatchMode: declines && again ? "steer" : dispatchMode,
          reply: { held, ids, startsOver, history, waited: true },
        });
        over();
        sayReplySent();
      },
      handBack: (reason) => {
        over();
        if (deleted.has(key)) return;
        if (startsOver) fresh.add(key);
        if (history === "keep") keepsHistory.add(key);
        setDraft(key, (current) =>
          current.editing ? giveTo(current, content) : mergeDrafts(content, current),
        );
        const where = target() === key ? "" : ` (It is in the draft of “${to.title}”.)`;
        if (reason === null) store.setStatus(`Taken back.${where}`, "info");
        else {
          sendFailures.set(key, reason);
          store.setStatus(`Not sent: ${reason}${where}`, "error");
        }
      },
    };
  };
  /**
   * The message each draft was given back for want of an answer. The MC may have it, so the
   * same message goes again as the same command, which the MC takes once.
   */
  const unanswered = new Map<
    string,
    { readonly ids: TuiSendIds; readonly message: DraftMessage }
  >();
  const stillSending = () => store.setStatus("Still sending your previous message.", "info");
  /** The message sent straight from the prompt, until the MC has answered. */
  let direct: SentReply | null = null;

  /** Messages the MC never answered for, until the machine that was asked is listed again. */
  let unsettled = options.kept?.unsettled ?? [];
  /** Asks for them again, each as the same command, so the MC says what became of it. */
  const settleSends = () => {
    const { shell } = store.getState();
    if (!shell || unsettled.length === 0) return;
    const there = ({ machine, sent }: UnsettledSend) =>
      machine === null ||
      shell.projects.some((project) => project.machineId === machine) ||
      (sent.kind === "reply" && rowOf(sent.to.id) !== undefined);
    const ready = unsettled.filter(there);
    if (ready.length === 0) return;
    unsettled = unsettled.filter((send) => !ready.includes(send));
    store.setStatus("Checking whether your last message was sent…", "busy");
    for (const { sent, uploads: files } of ready) {
      let message: OutgoingMessage;
      if (sent.kind === "reply") {
        // The pick was the last composer's: what it sent is in `asked`.
        const held = { ...sent.held, pick: undefined };
        heldSends.add(held);
        message = replyMessage({ ...sent, held });
      } else {
        message = threadMessage(
          // Its draft is gone, and a new one can have the id that draft had.
          { ...sent, draft: { ...sent.draft, draftId: sent.ids.messageId } },
          () => {
            rememberModel(sent.input.modelSelection);
            store.setStatus("Thread created.", "success");
          },
          (reason) => {
            const where = giveNewThread(revived(sent.draft, sent.ids.messageId), sent.content);
            store.setStatus(`create failed: ${reason}${where}`, "error");
          },
        );
      }
      uploads.settle({ ...message, uploads: files });
    }
  };

  /**
   * Opens a side chat of the thread and asks it what `question` holds: nothing goes to the thread
   * itself. It runs on what the thread's prompt shows, sent there or not. Without `typed`, the
   * draft the question was written in, the thread's prompt stays as it is.
   */
  const askBeside = (detail: OrchestrationThread, question: Draft, typed: Draft | null) => {
    const key = threadTarget(detail.id);
    const beside = options.sideChats;
    if (!beside) return;
    if (replyPending) return stillSending();
    const refused = (reason: string) => {
      if (typed) sendFailures.set(key, reason);
      store.setStatus(`No side chat: ${reason}`, "warning");
      publish();
    };
    const why = beside.refusal(detail.id);
    if (why !== null) return refused(why);
    if (attachmentCount(question) > 0)
      return refused("a side chat takes text only. Take the files off, or ask in the thread.");
    sendFailures.delete(key);
    replyPending = true;
    replyKey = key;
    store.setStatus("Starting a side chat…", "busy");
    publish();
    const start = async () => {
      // A mode or model the user changed here is the thread's by the time it is copied.
      await ownChangesSettled(detail.id);
      const interactionMode = threadInteraction(detail);
      const picked = modelOverrides.get(detail.id)?.selection;
      const chat = await beside.open(detail.id, {
        interactionMode,
        ...(picked ? { modelSelection: picked } : {}),
      });
      if (typed) setDraft(key, (current) => withoutSent(current, typed));
      if (!holdsAnything(question)) return store.setStatus("Side chat opened.", "success");
      // The question is the side chat's from here on: refused, it waits in its prompt.
      const there = threadTarget(chat);
      setDraft(there, () => contentOf(question));
      const { text, context } = messageOf(question, [], threadMachine(detail.id));
      try {
        beside.sending(chat);
        await client.sendReply(
          { id: chat, runtimeMode: detail.runtimeMode, interactionMode },
          text,
          [],
          undefined,
          context,
          undefined,
          undefined,
          sendIds(),
        );
        setDraft(there, (current) => withoutSent(current, contentOf(question)));
        store.setStatus("Asked in a side chat.", "success");
      } catch (error) {
        sendFailures.set(there, errorText(error));
        store.setStatus(`Not sent: ${errorText(error)}`, "error");
      }
    };
    void track(
      start()
        .catch((error: unknown) => refused(errorText(error)))
        .finally(() => {
          replyPending = false;
          publish();
        }),
    );
  };

  /** Sends the prompt to the open thread; true once the message is on its way. */
  const sendReply = (dispatchMode?: "queue"): boolean | undefined => {
    const ahead = uploads.outgoing();
    if (replyPending) return void stillSending();
    const detail = selectedDetail();
    const key = target();
    const draft = draftFor(key);
    const typed = draft.text.trim();
    if (!holdsAnything(draft)) return;
    if (!detail || !key) {
      const away = awayMachine();
      store.setStatus(
        away
          ? `${away} is offline.`
          : `Select a thread (${threadKeys() ? `${threadKeys()} or ` : ""}click) to send a message.`,
        away ? "warning" : "info",
      );
      return;
    }
    if (draft.editing) {
      saveQueuedEdit(detail.id, key, draft);
      return;
    }
    if (typed.toLowerCase() === `/${FRESH_COMMAND.name}` && canStartFresh()) {
      armFresh(key);
      return;
    }
    if (resumeUnderWay(detail.id)) return;
    // The machine it is leaving would refuse the message: the draft waits for the thread.
    const moving = rowOf(detail.id)?.moving;
    if (moving) {
      store.setStatus(
        `${detail.title} is moving to ${moving.label}. Send the message once it has arrived.`,
        "error",
      );
      return;
    }
    // The draft stays as typed: it is sent when the user asks again, once connected.
    if (options.offline?.()) {
      sendFailures.set(key, OFFLINE_REASON);
      store.setStatus("Not sent: not connected.", "error");
      publish();
      return;
    }
    const left = leftElsewhere(detail, draft);
    if (left) {
      sendFailures.set(key, left);
      store.setStatus(`Not sent: ${left}`, "error");
      publish();
      return;
    }
    const message = messageOf(draft, [], threadMachine(detail.id));
    const { text, attachments } = message;
    const files = draft.files ?? [];
    // "/usage-limits" is answered here, from what the MC knows: no turn runs for it.
    const provider = activeProvider();
    if (
      text === typed &&
      attachments.length + files.length === 0 &&
      isUsageLimitsCommand(typed) &&
      provider &&
      hasProviderUsageLimits(provider.driver, providers, usageSources)
    ) {
      showLimits(key, provider);
      return;
    }
    closeLimits();
    const reason = cannotRun(threadModel(detail), "send", detail.projectId);
    if (reason) {
      sendFailures.set(key, reason);
      store.setStatus(`Not sent: ${reason}`, "error");
      publish();
      return;
    }
    const question = askedBeside(draft);
    if (question !== null) {
      askBeside(detail, { ...draft, text: question }, draft);
      return;
    }
    // A message sent while approvals wait redirects the agent: they are declined first, and it
    // steers the turn that waited on them. "Queue message" leaves them to be answered, and so
    // does a fresh session: it starts once the turn has ended.
    const startsOver = startsFresh(key);
    const declines = dispatchMode !== "queue" && !startsOver;
    const redirects = declines && derivePendingApprovals(detail.activities).length > 0;
    const history: HistoryChoice | null =
      compactChip() === null || !waitsForCompaction(text)
        ? null
        : keepsHistory.has(key)
          ? "keep"
          : "compact";
    const waits =
      uploads.attachments(files) === null || ahead.some(({ lane }) => lane === detail.id);
    // A declined approval cannot be undone, so it never waits for a file that may yet fail.
    if (redirects && waits) {
      sendFailures.set(key, WAIT_FOR_UPLOADS);
      store.setStatus(`Not sent: ${WAIT_FOR_UPLOADS}`, "warning");
      publish();
      return;
    }
    sendFailures.delete(key);
    resumeRefusals.delete(key);
    const before = unanswered.get(key);
    unanswered.delete(key);
    const ids = before && Bun.deepEquals(before.message, message) ? before.ids : sendIds();
    if (files.length > 0 || ahead.length > 0) {
      const content = contentOf(draft);
      sendLater(detail, key, content, redirects, dispatchMode, startsOver, history, ids);
      return true;
    }
    replyPending = true;
    replyKey = key;
    store.setStatus("Sending reply…", "busy");
    publish();
    const held = holdSend(detail);
    const to = detail;
    const content = contentOf(draft);
    const how = { declines, dispatchMode, startsOver, history };
    direct = { kind: "reply", ids, to, key, content, held, ...how };
    const sent = () => {
      if (startsOver) fresh.delete(key);
      // The choice was for this message; one that failed keeps it.
      if (history !== null) keepsHistory.delete(key);
      // Clear only what was sent; text typed while sending stays, and goes on where it was.
      setDraft(key, (current) => withoutSent(current, draft));
      const { text: rest } = draftFor(key);
      if (rest && key === target()) options.onTextCompleted?.(rest);
    };
    const late = (taken: boolean) => {
      // Sent again since, which has an answer of its own.
      if (unanswered.get(key)?.ids !== ids) return;
      unanswered.delete(key);
      if (!taken) return;
      sendFailures.delete(key);
      sent();
      store.setStatus("Reply sent.", "success");
      publish();
    };
    void track(
      transmit(detail, message, {
        declines,
        dispatchMode,
        reply: { held, ids, startsOver, history, waited: false, late },
      }).then(
        () => {
          replyPending = false;
          direct = null;
          sent();
          sayReplySent();
          publish();
        },
        (error: unknown) => {
          replyPending = false;
          direct = null;
          if (error instanceof SendUnanswered) unanswered.set(key, { ids, message });
          // The status line has room for a few words; the composer says it in full.
          const reason = errorText(error);
          sendFailures.set(key, reason);
          if (error instanceof SelectionMoved) store.setStatus(reason, "warning");
          else store.setStatus(`send failed: ${reason}`, "error");
          publish();
        },
      ),
    );
    return true;
  };

  /** Sends to the page; a refusal keeps all the prompt holds, and says why in it. */
  const submitPage = (page: ComposerPage) => {
    if (replyPending) return stillSending();
    const key = page.key;
    const submitted = draftFor(key);
    if (!holdsAnything(submitted)) return;
    if (options.offline?.()) {
      sendFailures.set(key, OFFLINE_REASON);
      store.setStatus("Not sent: not connected.", "error");
      publish();
      return;
    }
    uploads.hold();
    const uploaded = uploads.attachments(submitted.files ?? []);
    if (uploaded === null) {
      store.setStatus(WAIT_FOR_UPLOADS, "warning");
      return;
    }
    // A file's `@path` goes as it was typed, for plain words are written on the page.
    const sent = { ...contentOf(submitted), references: [] };
    const place = pagePlace(page);
    const { text, attachments, context } = messageOf(sent, uploaded, place);
    const ask = { content: sent, place };
    asking.add(ask);
    sendFailures.delete(key);
    resumeRefusals.delete(key);
    replyPending = true;
    replyKey = key;
    publish();
    void track(
      page
        .submit({
          text,
          attachments,
          context,
          mentions: !!submitted.contexts?.length,
          projectId: pageProjectId(page),
          modelSelection: pageModel(page),
          runtimeMode: pageRuntime(page),
          interactionMode: pageInteraction(page),
        })
        .then(
          (refused) => refused,
          (error: unknown) => errorText(error),
        )
        .then((refused) => {
          replyPending = false;
          if (refused !== null) {
            // The files are the draft's alone again: one taken off it meanwhile can go.
            asking.delete(ask);
            uploads.sync();
            sendFailures.set(key, refused);
            publish();
            return;
          }
          uploads.taken(submitted.files ?? []);
          asking.delete(ask);
          // Clear only what was sent; text typed while sending stays.
          setDraft(key, (current) => withoutSent(current, submitted));
        }),
    );
  };

  const interrupt = () => {
    const page = openPage();
    if (page) {
      if (page.agentActive) page.stop();
      return;
    }
    const detail = selectedDetail();
    if (!detail) return;
    if (!isWorking(detail)) {
      if (leftRunning(detail)) stopLeftRunning(detail.id);
      return;
    }
    void track(
      client
        .interrupt(detail.id)
        .catch((error: unknown) =>
          store.setStatus(`Failed to stop the turn. ${errorText(error)}`, "error"),
        ),
    );
    if (detail.latestTurn) options.onInterrupt?.(detail.latestTurn.turnId);
    store.setStatus("Interrupt sent.", "success");
  };

  /** The finished turn left work running (a dev server, a subagent), which Stop ends. */
  const leftRunning = (detail: OrchestrationThread) =>
    ((detail as TuiThreadExtras).pendingBackgroundTasks ?? []).length > 0;
  const stopLeftRunning = (threadId: ThreadId) => {
    store.setStatus("Stopping background work…");
    void track(
      client.interrupt(threadId).then(
        (asked) =>
          asked
            ? store.setStatus("Asked the background work to stop.", "success")
            : store.setStatus("The background work had already ended.", "info"),
        (error: unknown) =>
          store.setStatus(`Failed to stop background work. ${errorText(error)}`, "error"),
      ),
    );
  };

  // Force stop is offered once the agent left the user's Stop unanswered (runStop.unresponsive).
  const forceStop = () => {
    const detail = selectedDetail() as (OrchestrationThread & TuiThreadExtras) | null;
    const stop = detail?.runStop;
    if (!detail || !stop?.unresponsive) {
      store.setStatus("Force stop is offered once the agent does not answer a Stop.", "info");
      return;
    }
    void track(
      client.forceStop(detail.id, stop.runId).then(
        () => store.setStatus("Force stop sent.", "success"),
        (error: unknown) => store.setStatus(`Failed to force stop. ${errorText(error)}`, "error"),
      ),
    );
  };

  // A Stop holds the thread's queue; this lets its saved messages run again.
  const resumeQueue = () => {
    const detail = selectedDetail() as (OrchestrationThread & TuiThreadExtras) | null;
    if (!detail || detail.queueHeld !== true) {
      store.setStatus("The queue is not held.", "info");
      return;
    }
    void track(
      client.resumeQueue(detail.id).then(
        () => store.setStatus("Queue resumed.", "success"),
        (error: unknown) =>
          store.setStatus(`Failed to resume the queue. ${errorText(error)}`, "error"),
      ),
    );
  };

  /** Threads with a `goalCommand` on its way. */
  const goalAsked = new Set<string>();
  /**
   * Sends "/goal clear" or "/goal resume" to the open thread, as if typed: the MC decides what
   * becomes of the running turn. What the prompt holds stays there.
   */
  const goalCommand = (command: keyof GoalControls) => {
    const detail = newDraft || openPage() ? null : selectedDetail();
    if (!detail || !goalControls(detail)[command]) {
      const waits = detail !== null && command === "resume" && isWorking(detail);
      store.setStatus(
        waits && (detail as TuiThreadExtras).goal?.resumable
          ? "The goal can be resumed once the turn ends."
          : `There is no goal to ${command}.`,
        "info",
      );
      return;
    }
    if (goalAsked.has(detail.id)) return;
    const moving = rowOf(detail.id)?.moving;
    const refusal = moving
      ? `${detail.title} is moving to ${moving.label}.`
      : options.offline?.()
        ? "Not connected."
        : cannotRun(threadModel(detail), "send", detail.projectId);
    const failed = (reason: string) =>
      store.setStatus(`Failed to ${command} the goal. ${reason}`, "error");
    if (refusal) return failed(refusal);
    goalAsked.add(detail.id);
    void track(
      transmit(
        detail,
        { text: `/goal ${command}`, attachments: [], context: undefined },
        { declines: false },
      )
        .then(
          () => store.setStatus(`Asked the agent to ${command} the goal.`, "success"),
          (error: unknown) => failed(errorText(error)),
        )
        .finally(() => goalAsked.delete(detail.id)),
    );
  };

  const queueBusy = new Set<string>();
  // A queued message's row controls, the palette and the leader keys (g, m, d). Without a row
  // named, the one queued message is the target and several are picked from a list.
  // Send now joins or replaces the running turn, or starts first on a stopped thread. Remove
  // drops it. Edit loads it into the prompt; sending then saves it in its place in line
  // (`queued-run.edit`) and gives back what was typed before. The MC answers a refusal in words.
  const queuedAction = (payload: unknown, kind: "now" | "remove" | "edit") => {
    const detail = selectedDetail();
    if (!detail) return;
    const given = (payload as { runId?: unknown } | null)?.runId;
    // A new-thread draft or a Space page owns the prompt, so an edit would load into it and
    // its send would start a thread or ask the page instead of saving the queued message.
    if (kind === "edit" && (newDraft || openPage())) {
      store.setStatus("Close the new thread or the page to edit a queued message.", "info");
      return;
    }
    const queuedMessages = detail.messages.flatMap((m) => {
      const queued = (m as { queued?: TuiQueuedMessage }).queued;
      return queued ? [{ runId: queued.runId, message: m, queued }] : [];
    });
    if (kind === "now" && queuedMessages.some((m) => m.queued.mustWait)) {
      store.setStatus("This agent can't take a message until its turn ends.", "info");
      return;
    }
    // Without a row to act on (the palette, the leader keys) more than one queued message asks
    // which; the row controls name theirs.
    if (given === undefined && queuedMessages.length > 1) {
      pick({
        title: { now: "send now", remove: "remove", edit: "edit" }[kind] + " · queued message",
        options: queuedMessages.map((m, at) => ({
          label: `${at + 1}. ${
            withoutFileLinks(drawnMessageText(m.message))
              .text.split("\n", 1)[0]!
              .trim()
              .slice(0, 80) ||
            (m.message.attachments ?? []).map(({ name }) => name).join(", ") ||
            "(no text)"
          }`,
          value: m.runId,
        })),
        onChoose: (runId) => queuedAction({ runId }, kind),
      });
      return;
    }
    const picked = queuedMessages.find((m) => (given === undefined ? true : m.runId === given));
    if (!picked) {
      store.setStatus("Nothing is queued.", "info");
      return;
    }
    if (kind === "edit") {
      const original = draftOfMessage(picked.message, threadMachine(detail.id), nextCitationId);
      setDraft(target(), (draft) => ({
        ...original,
        editing: {
          runId: picked.runId,
          messageId: picked.message.id,
          original,
          // Another message's edit gives way to this one; the draft under it stays there.
          stashed: draft.editing?.stashed ?? contentOf(draft),
          returned: draft.editing?.returned,
        },
      }));
      options.onTextCompleted?.(draftFor(target()).text);
      store.setStatus("Editing the queued message. Send saves it, Esc cancels.", "info");
      return;
    }
    // The message being edited is not sent or removed from under its edit.
    if (draftFor(target()).editing?.runId === picked.runId) {
      store.setStatus("Save or cancel the edit first.", "info");
      return;
    }
    // One queue action at a time per thread, as on the desktop: a second waits for the MC's
    // answer instead of racing the first at the same run.
    if (queueBusy.has(detail.id)) {
      store.setStatus("Wait for the queue to answer.", "info");
      return;
    }
    const threadId = detail.id;
    queueBusy.add(threadId);
    const active = detail.session?.activeTurnId ?? null;
    const done = { now: "Sent now.", remove: "Removed from the queue." }[kind];
    void track(
      (kind === "now"
        ? client.sendQueuedNow(threadId, picked.runId, active === null ? null : String(active))
        : client.removeQueued(threadId, picked.runId)
      )
        .then(
          () => store.setStatus(done, "success"),
          (error: unknown) =>
            store.setStatus(`Failed to change the queue. ${errorText(error)}`, "error"),
        )
        .finally(() => queueBusy.delete(threadId)),
    );
  };

  // Ends an open edit of a queued message: the queued message stays as it was and the draft
  // typed before the edit comes back.
  const cancelQueuedEdit = (): boolean => {
    const key = target();
    const draft = draftFor(key);
    if (!draft.editing) return false;
    const { stashed } = draft.editing;
    setDraft(key, (current) => afterEdit(current, stashed));
    store.setStatus("Edit cancelled. The queued message is unchanged.", "info");
    return true;
  };

  // The message being edited left the queue (the MC sent it, or it was removed elsewhere): the
  // edit ends and is never sent as a new message. A changed edit over an empty draft is kept
  // whole in the prompt, as nothing else holds it; otherwise the draft typed before comes back.
  const endVanishedEdit = (detail: OrchestrationThread | null) => {
    if (!detail) return;
    const key = threadTarget(detail.id);
    const editing = drafts.get(key)?.editing;
    if (!editing) return;
    const stillQueued = detail.messages.some(
      (m) => (m as { queued?: TuiQueuedMessage }).queued?.runId === editing.runId,
    );
    if (stillQueued) return;
    const edit = contentOf(draftFor(key));
    const changed = editChanges(edit, editing.original);
    const keep = !holdsAnything(editing.stashed) && (changed.text || changed.parts);
    setDraft(key, (current) => afterEdit(current, keep ? edit : editing.stashed));
    store.setStatus(
      keep
        ? "The queued message is no longer queued. Your unsaved edit was kept in the composer."
        : changed.text || changed.parts
          ? "The queued message is no longer queued. Your unsaved edit was discarded."
          : "The queued message is no longer queued. The edit ended.",
      "warning",
    );
  };

  // Saves of an edited queued message go out one after another, so an older save never lands
  // after a newer one.
  let editSaves: Promise<unknown> = Promise.resolve();
  const saveQueuedEdit = (
    threadId: OrchestrationThread["id"],
    key: string | null,
    draft: Draft,
  ) => {
    const editing = draft.editing!;
    const edit = contentOf(draft);
    const uploaded = uploads.attachments(edit.files ?? []);
    if (uploaded === null) {
      store.setStatus(WAIT_FOR_UPLOADS, "warning");
      return;
    }
    const { text, attachments, context } = messageOf(edit, uploaded, promptMachine());
    const parts = editChanges(edit, editing.original).parts
      ? {
          messageId: editing.messageId as MessageId,
          attachments,
          context: context ?? { version: 1 as const, records: [] },
        }
      : undefined;
    // The edit is kept to be sent next, and the draft goes back to what it was.
    savingEdits.add(edit);
    setDraft(key, (current) => afterEdit(current, editing.stashed));
    editSaves = editSaves.then(() =>
      track(
        client.editQueued(threadId, editing.runId, text, ...(parts ? [parts] : [])).then(
          () => {
            savingEdits.delete(edit);
            uploads.sync();
            store.setStatus("Queued message saved.", "success");
          },
          (error: unknown) => {
            savingEdits.delete(edit);
            // Back in the prompt, still the edit, so nothing written is lost. An edit begun
            // since keeps the prompt: this one joins the draft under it.
            setDraft(key, (current) =>
              current.editing
                ? giveTo(current, edit)
                : {
                    ...edit,
                    editing: { ...editing, stashed: contentOf(current), returned: undefined },
                  },
            );
            store.setStatus(
              `Could not save the edited queued message. ${errorText(error)}`,
              "error",
            );
          },
        ),
      ),
    );
  };

  /**
   * Goes on now from the limit that ended run `runId`: the agent is told to continue, in the
   * thread it was pressed in, on the model and in the modes shown there then. The prompt is
   * the user's next message and stays as it is; what the limit left queued runs after it.
   */
  const resumeLimited = (row: TuiThreadShell, runId: string) => {
    // Pressed already, or a message waits or is on its way, which goes on from the limit too.
    if (resumedLimits.get(row.id) === runId || heldFor(row.id).length > 0) {
      if (uploads.outgoing().some(({ lane }) => lane === row.id))
        store.setStatus("The message waiting for this thread goes on from the limit.", "info");
      return;
    }
    const key = threadTarget(row.id);
    const failed = (reason: string) => {
      resumedLimits.delete(row.id);
      // The open thread's composer says it in full; the status line only names another thread.
      if (target() === key) {
        resumeRefusals.set(key, { runId, reason: `Not resumed: ${reason}` });
        store.setStatus("Not resumed.", "error");
      } else store.setStatus(`${row.title} was not resumed: ${reason}`, "error");
      publish();
    };
    resumeRefusals.delete(key);
    const open = selectedDetail();
    const shown = open?.id === row.id ? open : row;
    // The model shown goes with it, so one chosen elsewhere meanwhile is not run unseen.
    const pick =
      modelOverrides.get(row.id) ??
      (shown.selectionRevision === undefined ? undefined : pickHere(shown, shown.modelSelection));
    const reason = row.moving
      ? `it is moving to ${row.moving.label}. Resume it once it has arrived.`
      : options.offline?.()
        ? `${OFFLINE_REASON}.`
        : cannotRun(pick?.selection ?? shown.modelSelection, "resume", row.projectId);
    if (reason) return failed(reason);
    resumedLimits.set(row.id, runId);
    const failedBefore = failedModes.get(row.id);
    store.setStatus(`Resuming ${row.title}…`, "busy");
    void track(
      transmit(
        shown,
        { text: CONTINUE_PROMPT, attachments: [], context: undefined },
        {
          declines: false,
          resume: {
            held: holdSend(shown, "resume", pick),
            check: () => {
              const unsaved = failedModes.get(row.id);
              if (unsaved && unsaved !== failedBefore)
                throw new Error(`the mode chosen for it was not saved (${unsaved.reason}).`);
            },
          },
        },
      ).then(
        () => {
          store.setStatus(`Resumed ${row.title}.`, "success");
          publish();
        },
        (error: unknown) => failed(errorText(error)),
      ),
    );
  };

  // Resume a stopped run: the MC sends its unsent request again or says why it cannot. One a
  // usage limit ended goes on instead (`resumeLimited`), on the open thread or the one named.
  // The draft is the user's next message and stays as it is.
  const resumeRun = (payload?: unknown) => {
    const detail = selectedDetail() as (OrchestrationThread & TuiThreadExtras) | null;
    const named = field(payload, "threadId") ?? detail?.id;
    const row = typeof named === "string" ? rowOf(named) : undefined;
    const limited = limitedRun(row);
    // A line pressed for a run the thread has moved past resumes nothing.
    const pressed = field(payload, "runId");
    const isPressed = (run: string) => pressed === undefined || pressed === run;
    if (row && limited !== null && isPressed(limited)) return resumeLimited(row, limited);
    const runId = detail?.resumableRunId;
    if (!detail || runId === undefined || named !== detail.id || !isPressed(runId)) {
      store.setStatus("Nothing to resume.", "info");
      return;
    }
    const key = target();
    void track(
      client.resumeRun(detail.id, runId).then(
        () => {
          if (key) resumeRefusals.delete(key);
          store.setStatus("Resumed.", "success");
          publish();
        },
        (error: unknown) => {
          // The status line clips; the composer says it in full.
          if (key) resumeRefusals.set(key, { runId, reason: errorText(error) });
          store.setStatus(errorText(error), "error");
          publish();
        },
      ),
    );
  };

  // A refusal notice's Allow: the project's allowed hosts gain the host, from the thread's
  // next turn. The MC then marks the notice allowed and it stops offering.
  const allowHost = () => {
    const detail = selectedDetail() as (OrchestrationThread & TuiThreadExtras) | null;
    const allowable = detail?.allowableHost;
    if (!detail || !allowable) {
      store.setStatus("No refused host to allow.", "info");
      return;
    }
    void track(
      client.allowSandboxHost(detail.id, allowable.itemId).then(
        () => store.setStatus(`Allowing ${allowable.host}.`, "success"),
        (error: unknown) =>
          store.setStatus(`Failed to allow the host: ${errorText(error)}`, "error"),
      ),
    );
  };

  /** Puts a conversation's message that still waits back in the prompt: the last, unless named. */
  const takeBack = (lane: string | undefined, id?: unknown) => {
    const waiting = uploads
      .outgoing()
      .findLast((entry) => entry.lane === lane && !entry.sending && (!id || entry.id === id));
    if (waiting) uploads.takeBack(waiting.id);
    else store.setStatus("The message is already being sent.", "info");
  };

  const escape = () => {
    if (newDraft) {
      if (sendingDraft()) {
        // One that still waits for its files comes back; once it is being made it cannot.
        takeBack(`${NEW_TARGET}:${newDraft.draftId}`);
        return;
      }
      if (switchPending) {
        store.setStatus("Wait for the branch switch to finish.", "info");
        return;
      }
      const draft = draftFor(NEW_TARGET);
      // Esc clears the task first; an empty draft closes.
      if (draft.text.length > 0 || attachmentCount(draft) > 0)
        setDraft(NEW_TARGET, () => EMPTY_DRAFT);
      else closeNewThread();
      return;
    }
    if (cancelQueuedEdit()) return;
    const key = target();
    const draft = draftFor(key);
    if (draft.text.length > 0 || attachmentCount(draft) > 0) {
      setDraft(key, () => EMPTY_DRAFT);
      return;
    }
    const page = openPage();
    if (page) {
      // As a thread's prompt stops its turn; with nothing running, the page has the keys.
      if (page.agentActive) page.stop();
      else page.leave();
      return;
    }
    if (dismissFresh()) return;
    const detail = selectedDetail();
    if (detail && isWorking(detail)) interrupt();
  };

  // ── Attachments ──────────────────────────────────────────────────────────

  const canAttach = (key: string | null): key is string => {
    if (!key) {
      store.setStatus("Select a thread before attaching an image.", "warning");
      return false;
    }
    const detail = selectedDetail();
    if (
      !newDraft &&
      !openPage() &&
      detail &&
      derivePendingUserInputs(detail.activities).length > 0
    ) {
      store.setStatus("Answer the pending question before attaching an image.", "warning");
      return false;
    }
    return hasRoom(key);
  };
  const hasRoom = (key: string): boolean => {
    if (attachmentCount(draftFor(key)) + imageLoads.size < PROVIDER_SEND_TURN_MAX_ATTACHMENTS)
      return true;
    store.setStatus(
      `You can attach up to ${PROVIDER_SEND_TURN_MAX_ATTACHMENTS} images.`,
      "warning",
    );
    return false;
  };

  /** Take a place in the draft for an image being read: `add` puts it there, `end` lets go. */
  const startImageLoad = (key: string) => {
    const load = { key };
    const order = (loadCount += 1);
    imageLoads.add(load);
    return {
      add: (image: ComposerImageAttachment) => {
        loadOrder.set(image, order);
        setDraft(key, (current) => {
          if (
            attachmentCount(current) >= PROVIDER_SEND_TURN_MAX_ATTACHMENTS ||
            current.images.some((entry) => entry.relativePath === image.relativePath)
          )
            return current;
          const after = current.images.findIndex((entry) => (loadOrder.get(entry) ?? 0) > order);
          const at = after < 0 ? current.images.length : after;
          return { ...current, images: current.images.toSpliced(at, 0, image) };
        });
      },
      end: () => imageLoads.delete(load),
    };
  };

  /** An image still being read would miss a message sent now: the draft waits for it. */
  const waitsForImage = (verb = "Send"): boolean => {
    const key = target();
    if (![...imageLoads].some((load) => load.key === key)) return false;
    store.setStatus(`Still adding an image. ${verb} again once it is attached.`, "info");
    return true;
  };

  const promptStash =
    options.promptStash &&
    createPromptStash({
      store: options.promptStash,
      status: store.setStatus,
      pick: (request) => void pick({ ...request, returnMode: options.mode() }),
      nowMs: options.nowMs ?? Date.now,
      environmentId: () => options.environmentId?.() ?? null,
      decode,
      key: () => keyName("composer.stash"),
    });
  /** Declined where the keys are not the prompt's own, or it answers an approval or a question. */
  const stash = (does: "stash" | "restore" | "delete"): boolean => {
    const key = target();
    const detail = newDraft || openPage() ? null : selectedDetail();
    if (
      !promptStash ||
      !key ||
      !["compose", "newThread", "pagePrompt"].includes(options.mode()) ||
      (detail && derivePendingApprovals(detail.activities).length > 0) ||
      (!newDraft && !openPage() && options.question?.())
    )
      return false;
    if (waitsForImage(does === "restore" ? "Restore" : "Stash")) return true;
    if (draftFor(key).editing) {
      store.setStatus("Save the queued message first, or press Esc to leave it as it was.", "info");
      return true;
    }
    const prompt: StashPrompt = {
      draft: () => draftFor(key),
      set: (update) => {
        setDraft(key, update);
        if (key === target()) options.onTextCompleted?.(draftFor(key).text);
      },
      hold: () => startImageLoad(key).end,
      page: openPage() !== null,
    };
    if (does !== "stash" || !promptStash.stash(prompt))
      promptStash.open(prompt, does !== "delete", (work) => void track(work));
    return true;
  };

  const loadImage = async (key: string, imagePath: string): Promise<boolean> => {
    const refused = unreadableImage(imagePath);
    if (refused) {
      store.setStatus(refused, "warning");
      return false;
    }
    if (draftFor(key).images.some((image) => image.relativePath === imagePath)) {
      store.setStatus(`${NodePath.basename(imagePath)} is already attached.`, "info");
      return true;
    }
    if (!canAttach(key)) return false;
    const load = startImageLoad(key);
    store.setStatus(`Adding ${NodePath.basename(imagePath)}…`, "busy");
    try {
      const platformPath = client.hostPlatform === "win32" ? NodePath.win32 : NodePath.posix;
      let prepare: () => Promise<ComposerImageAttachment>;
      if (platformPath.isAbsolute(imagePath)) {
        const bytes = await options.readLocalImage(imagePath);
        const mimeType = imageMimeTypeForPath(imagePath);
        if (!mimeType) {
          store.setStatus("Select a supported image file.", "warning");
          return false;
        }
        prepare = () => prepareComposerImageBytes(imagePath, mimeType, bytes, decode);
      } else {
        const file = await client.readFileBase64(composerCwd(), imagePath);
        if (!file) throw new Error("Could not read the pasted image path.");
        prepare = () => prepareComposerImage(imagePath, file, decode);
      }
      // Validation and decode failures are the pasted-image route's warning:
      // the file is not an image we can show. Only the reads above pin as errors.
      let image: ComposerImageAttachment;
      try {
        image = await prepare();
      } catch (error) {
        store.setStatus(errorText(error), "warning");
        return false;
      }
      load.add(image);
      store.setStatus(`Attached ${image.upload.name}.`, "success");
      return true;
    } catch (error) {
      store.setStatus(errorText(error), "error");
      return false;
    } finally {
      load.end();
    }
  };

  const attachPath = (rawPath: string) => {
    const key = target();
    if (!key) {
      store.setStatus("Select a thread before attaching an image.", "warning");
      return;
    }
    void track(loadImage(key, rawPath));
  };

  const pasteBytes = (bytes: Uint8Array, mimeType: string) => {
    const key = target();
    if (!canAttach(key)) return;
    const refused = unreadableImage("clipboard image", mimeType);
    if (refused) {
      store.setStatus(refused, "warning");
      return;
    }
    const extension = imageExtensionForMimeType(mimeType);
    if (!extension) {
      store.setStatus("Paste a supported image format.", "warning");
      return;
    }
    clipboardSequence += 1;
    const name = `clipboard-image-${clipboardSequence}.${extension}`;
    const load = startImageLoad(key);
    store.setStatus("Adding pasted image…", "busy");
    void track(
      prepareComposerImageBytes(name, mimeType, bytes, decode)
        .then(
          (image) => {
            load.add(image);
            store.setStatus(`Attached ${image.upload.name}.`, "success");
          },
          // A decoder failure means the bytes are not an image we can show.
          () => store.setStatus("Paste a supported image format.", "warning"),
        )
        .finally(load.end),
    );
  };

  /** Copied images go back in the prompt they are pasted in, in their order. */
  const pasteCopied = (images: ReadonlyArray<CopiedImage>) => {
    const key = target();
    for (const { id, name, mimeType, read } of images) {
      if (!canAttach(key)) return;
      const load = startImageLoad(key);
      store.setStatus(`Adding ${name}…`, "busy");
      void track(
        read()
          // Under its id, so that two images of one name both go in, and one pasted twice once.
          .then((bytes) => prepareComposerImageBytes(`${id}/${name}`, mimeType, bytes, decode))
          .then(
            (image) => {
              load.add(image);
              store.setStatus(`Attached ${name}.`, "success");
            },
            (error) => store.setStatus(`Could not attach ${name}: ${errorText(error)}`, "error"),
          )
          .finally(load.end),
      );
    }
  };

  /** The threads an "@" search names, latest first. */
  const mentionableThreads = (query: string): ReadonlyArray<TuiThreadShell> => {
    const { shell, selection } = store.getState();
    // The thread behind a page is not the one its prompt writes to.
    const own = newDraft || openPage() ? undefined : selection?.id;
    const names = namedBy(query);
    return (shell?.threads ?? [])
      .filter(
        (thread) =>
          names(thread.title) &&
          !thread.archivedAt &&
          thread.lineage?.relationshipToParent !== "subagent" &&
          !isSideChat(thread) &&
          thread.id !== own,
      )
      .toSorted((a, b) => b.updatedAt.localeCompare(a.updatedAt))
      .slice(0, MOST_THREADS);
  };

  /** Puts a listed thread on the draft, whichever of the cluster's machines it is on. */
  const referenceThread = (key: string, thread: Pick<TuiThreadShell, "id" | "title">): boolean => {
    const environmentId = threadMachine(thread.id);
    const away = awayOn(environmentId);
    const contextId = `thread_${thread.id}${away ? `_${away}` : ""}`;
    if (!environmentId || !/^[\w-]{1,128}$/.test(contextId)) return false;
    const label =
      truncate(oneLine(plainLines(thread.title)), COMPOSER_CONTEXT_LABEL_MAX_CHARS - 3) ||
      "Untitled thread";
    const record = {
      version: 1,
      contextId,
      kind: "thread",
      label,
      environmentId,
      threadId: thread.id,
      title: label,
    } as KnownComposerContextRecord;
    setDraft(key, (draft) => ({
      ...draft,
      contexts: [
        ...(draft.contexts ?? []).filter((held) => held.contextId !== record.contextId),
        record,
      ],
    }));
    return true;
  };

  /** A pasted reference to a thread in the list becomes the message's; any other stays a link. */
  const pasteThread = (text: string): boolean => {
    const link = parseThreadReference(text);
    const key = target();
    const answering = !newDraft && !openPage() && (options.question?.() ?? null) !== null;
    if (!link || !key || answering) return false;
    const found = linkedThreads(store.getState().shell, options.environmentId?.() ?? null)(link);
    return found.kind === "listed" && referenceThread(key, found.thread);
  };

  /**
   * A paste that names an image: the rest of its text goes in the prompt at once, ahead of what
   * is typed while the image is read, and so does the whole of it when it cannot be attached.
   */
  const pastePath = (text: string): boolean => {
    const key = target();
    if (!key) return false;
    const pasted = extractPastedImagePath(
      text,
      composerCwd(),
      options.homeDir,
      client.hostPlatform,
    );
    if (!pasted) return false;
    const rest = pasted.remainingText;
    let ahead = options.pasteAtCursor?.(rest) ?? null;
    if (ahead === null) {
      ahead = draftFor(key).text;
      setDraft(key, (draft) => ({ ...draft, text: draft.text + rest }));
    }
    const upToRest = ahead + rest;
    void track(
      loadImage(key, pasted.imagePath).then((attached) => {
        if (attached) return;
        setDraft(key, (draft) => ({
          ...draft,
          text: draft.text.startsWith(upToRest)
            ? `${ahead}${text}${draft.text.slice(upToRest.length)}`
            : `${draft.text}${text}`,
        }));
        if (key === target()) options.onTextCompleted?.(draftFor(key).text);
      }),
    );
    return true;
  };

  /**
   * Attaches a file of this machine: the bytes go to the MC, which may be another machine.
   * It is for the answer or the draft open now, whatever is open once the file has been read.
   */
  const attachFile = async (path: string) => {
    const key = target();
    const name = NodePath.basename(path);
    if (!key) {
      store.setStatus("Select a thread before attaching a file.", "warning");
      return;
    }
    // With a question open the file belongs to its answer.
    const answer = newDraft || openPage() ? null : (options.answers?.open() ?? null);
    const draftId = newDraft?.draftId;
    if (!answer) {
      if (imageMimeTypeForPath(path)) {
        await loadImage(key, path);
        return;
      }
      if (!canAttach(key)) return;
    }
    try {
      const { mimeType } = await options.openLocalFile!(path);
      const file: DraftFile = { id: NodeCrypto.randomUUID(), name, mimeType, path };
      if (answer) {
        if (options.answers!.attach(file, answer)) uploads.sync();
        else
          store.setStatus(
            `${name} was not attached: its question is not open any more.`,
            "warning",
          );
        return;
      }
      if (key === NEW_TARGET && newDraft?.draftId !== draftId) {
        store.setStatus(`${name} was not attached: its draft is not open any more.`, "warning");
        return;
      }
      if (draftFor(key).files?.some((held) => held.path === path)) {
        store.setStatus(`${name} is already attached.`, "info");
        return;
      }
      if (!hasRoom(key)) return;
      setDraft(key, (draft) => ({ ...draft, files: [...(draft.files ?? []), file] }));
    } catch {
      store.setStatus(`${name} could not be read.`, "error");
    }
  };

  /** What the user names to attach: an image goes in the message, any other file is uploaded. */
  const attach = (rawPath: string) => {
    const path = rawPath.startsWith("~/")
      ? NodePath.join(options.homeDir, rawPath.slice(2))
      : rawPath;
    const answering = !newDraft && !openPage() && (options.question?.() ?? null) !== null;
    if (NodePath.isAbsolute(path) && (answering || !imageMimeTypeForPath(path)))
      void track(attachFile(path));
    else attachPath(path);
  };

  const retryUploads = (id: unknown) => {
    const files = draftFor(target()).files ?? [];
    sendFailures.delete(target() ?? "");
    for (const file of files) if (!id || file.id === id) uploads.retry(file.id);
  };

  const removeAttachment = (id: unknown) =>
    setDraft(target(), (draft) =>
      withoutAttachment(draft, typeof id === "string" ? id : undefined),
    );

  // ── Context by trigger character ─────────────────────────────────────────

  const referencesIn = (draft: Draft) =>
    (draft.references ?? []).filter((path) => draft.text.includes(`@${path}`));

  /** The models a message can name, those the user hid left out. */
  const mentionable = () =>
    modelMentions(
      offeredModels().filter(
        ({ instanceId, model }) => !isModelHidden(settings, instanceId, model),
      ),
      providersIn(promptProjectId()),
    );

  /** The trigger just typed: "/" opening the prompt, "$", "@" or "#" opening a word. */
  const typedTrigger = (before: string, text: string): Trigger | null => {
    if (text.length !== before.length + 1 || !text.startsWith(before)) return null;
    const typed = text.at(-1);
    // A slash after other text still opens a menu, of skills (see `midLine`).
    if (typed === "/") return before === "" || /\s$/.test(before) ? "/" : null;
    if (typed !== "$" && typed !== "@" && typed !== "#") return null;
    return before === "" || /\s$/.test(before) ? typed : null;
  };

  /** `text` with `token` where the trigger character was typed (its end). */
  const completed = (text: string, trigger: string, token: string) =>
    `${text.endsWith(trigger) ? text.slice(0, -1) : text}${token} `;

  const completeTrigger = (trigger: string, token: string, reference?: string) => {
    setDraft(target(), (draft) => ({
      ...draft,
      text: completed(draft.text, trigger, token),
      ...(reference ? { references: [...new Set([...(draft.references ?? []), reference])] } : {}),
    }));
    options.onTextCompleted?.(draftFor(target()).text);
  };

  /**
   * "/" lists the provider's commands, "$" its skills, "@" the workspace's files and
   * the models and "#" the project's open pull requests, each in a searchable picker.
   * Esc leaves the character as typed.
   * With `answer`, a "$" typed there goes on there.
   */
  const openTriggerPicker = (trigger: Trigger, answer?: AnswerField) => {
    if (trigger === "#") {
      const projectId = promptProjectId();
      if (projectId === null || options.pullRequestsOff?.(projectId)) return;
      openPullRequestMenu({
        pick,
        list: () => track(client.listPullRequests(ProjectId.make(projectId))),
        onChoose: (link) => completeTrigger("#", link),
      });
      return;
    }
    // A "/" after other text on the draft (not its start) searches skills by name.
    const midLine = trigger === "/" && draftFor(target()).text.trim() !== "/";
    const model = activeModel();
    const entry = providers.find((candidate) => candidate.instanceId === model?.instanceId);
    if (trigger === "@") {
      // On a page, "@agent" leads the list: an ask, not a file.
      const page = openPage();
      const asking = page !== null && draftFor(target()).text === "@";
      const cwd = composerCwd();
      openMentionMenu({
        pick,
        search: (query, limit) => track(client.searchEntries(cwd, query, limit)),
        above: (query) => [
          ...(asking && "@agent".includes(query.toLowerCase())
            ? [
                {
                  label: "@agent",
                  description: `Ask an agent about this ${page?.on}`,
                  value: "@agent",
                },
              ]
            : []),
          ...matchModels(mentionable(), query).map((model) => ({
            label: modelChip(model),
            description: model.provider,
            value: model.token,
          })),
        ],
        below: (query) =>
          mentionableThreads(query).map((thread) => ({
            label: oneLine(plainLines(thread.title)),
            description: thread.machine
              ? `Thread on ${machineLabel(threadMachine(thread.id) ?? "")}`
              : "Thread",
            value: `${THREAD_VALUE}${thread.id}`,
          })),
        onChoose: (value) => {
          const picked = value.startsWith(THREAD_VALUE)
            ? rowOf(value.slice(THREAD_VALUE.length))
            : undefined;
          const key = target();
          if (picked && key && referenceThread(key, picked)) {
            setDraft(key, (draft) => ({ ...draft, text: draft.text.replace(/@$/, "") }));
            options.onTextCompleted?.(draftFor(key).text);
          } else if (value.startsWith(THREAD_VALUE)) {
            store.setStatus("That thread is no longer in the list.", "warning");
          } else if (value.startsWith("@") && !(asking && value === "@agent")) {
            completeTrigger("@", value, value.slice(1));
          } else completeTrigger("@", value);
        },
      });
      return;
    }
    // A provider with no commands (or skills) opens nothing: the character is just text.
    const page = openPage();
    if (trigger === "/" && page) {
      openKindPicker(page);
      return;
    }
    // The folder's own skills and commands are read, one read at a time: the
    // first time, again after five minutes as the desktop does, half a minute
    // after a read that failed, and at once when the MC kept them but its
    // providers no longer have them (it restarted). With nothing to offer
    // until the first read answers, the picker opens then, if the character is
    // still the last thing typed; otherwise it opens now on what there is.
    const cwd = skillsCwd();
    const folder = entry && cwd ? `${entry.instanceId}\n${cwd}` : null;
    const asked = folder ? foldersAsked.get(folder) : undefined;
    if (
      entry &&
      folder &&
      !asked?.reading &&
      (asked === undefined || Date.now() >= asked.stands || (asked.kept && !hasFolder(entry, cwd)))
    ) {
      foldersAsked.set(folder, { reading: true, kept: false, stands: Infinity });
      const own =
        trigger === "/" && !midLine
          ? providerCommands(entry).length > 0
          : (entry.skills ?? []).some((skill) => skill.enabled);
      const waits = !own && !hasFolder(entry, cwd);
      const key = target();
      const answered = (kept: boolean, after: number) => {
        foldersAsked.set(folder, { reading: false, kept, stands: Date.now() + after });
        const text = answer ? answer.text() : target() === key ? draftFor(key).text : null;
        if (waits && picker === null && text?.endsWith(trigger)) openTriggerPicker(trigger, answer);
      };
      void track(
        client
          .mcCall<{ readonly providers?: ReadonlyArray<ServerProvider> }>(
            "server.refreshProviders",
            {
              instanceId: entry.instanceId,
              cwd,
            },
          )
          .then(
            (result) => {
              if (result?.providers) providers = result.providers;
              const read = result?.providers?.find(
                (candidate) => candidate.instanceId === entry.instanceId,
              );
              answered(read ? hasFolder(read, cwd) : false, FOLDER_REREAD_MS);
            },
            () => answered(false, FOLDER_RETRY_MS),
          ),
      );
      if (waits) return;
    }
    const provider = entry ? providerInFolder(entry, cwd) : undefined;
    if (midLine) {
      // Mid-sentence "/thread" or "/tmp" is prose until it starts a skill's name
      // (the desktop's rule), so what is not a name's start stays as typed.
      const skills = (provider?.skills ?? []).filter((skill) => skill.enabled);
      if (skills.length === 0) return;
      const named = (query: string) => {
        const wanted = query.toLowerCase().replace(/^skill:/, "");
        return (
          skills.some((skill) => skill.name.toLowerCase().startsWith(wanted)) ||
          (query.length >= 3 && "skill:".startsWith(query.toLowerCase()))
        );
      };
      pick({
        title: "skills",
        searchable: true,
        leaves: (query) => query !== "" && !named(query),
        options: skills.map((skill) => ({
          label: `/skill:${skill.name}`,
          description: skill.shortDescription ?? skill.description ?? "",
          value: skill.name,
        })),
        onChoose: (name) => completeTrigger("/", `$${name}`),
      });
      return;
    }
    if (trigger === "/") {
      // A provider whose limits the MC knows also answers "/usage-limits" (here, not in a turn).
      const commands = [
        ...providerCommands(provider).filter(({ name }) => !modeCommand(name)),
        ...MODE_COMMANDS,
        ...(options.sideChats?.offered(selectedDetail()?.id ?? null) ? SIDE_CHAT_COMMANDS : []),
        ...(canStartFresh() ? [FRESH_COMMAND] : []),
      ];
      if (commands.length === 0) return;
      pick({
        title: "commands",
        searchable: true,
        // What follows "/side" is the question.
        leaves: (query) => query.includes(" ") && offersBeside(query.split(" ")[0]!),
        options: commands.map((command) => ({
          label: `/${command.name}`,
          description: command.description ?? "",
          value: command.name,
        })),
        onChoose: (name) => {
          // Answered here and takes no arguments: picking it is running it.
          const key = target();
          if (switchMode(name)) return;
          if (name === FRESH_COMMAND.name && key !== null && canStartFresh()) {
            armFresh(key);
            return;
          }
          if (name === USAGE_LIMITS_COMMAND.name && provider && key !== null && !newDraft) {
            showLimits(key, provider);
            return;
          }
          completeTrigger("/", `/${name}`);
        },
      });
      return;
    }
    if (!(provider?.skills ?? []).some((skill) => skill.enabled)) return;
    pick({
      title: "skills",
      searchable: true,
      // A price ("$5") is text: a digit starts a skill search only when a skill's name does.
      leaves: (query) =>
        /^\d/.test(query) &&
        !(provider?.skills ?? []).some(
          (skill) => skill.enabled && skill.name.toLowerCase().startsWith(query.toLowerCase()),
        ),
      options: (provider?.skills ?? [])
        .filter((skill) => skill.enabled)
        .map((skill) => ({
          label: `$${skill.name}`,
          description: skill.shortDescription ?? skill.description ?? "",
          value: skill.name,
        })),
      onChoose: (name) =>
        answer
          ? answer.set(completed(answer.text() ?? "", "$", `$${name}`))
          : completeTrigger("$", `$${name}`),
    });
  };

  /**
   * Drop a file's or a model's chip and what names it in the text (the last one, files
   * first, without a `path` or a `token`).
   */
  const removeReference = (payload: unknown) => {
    setDraft(target(), (draft) => {
      const path = field(payload, "path");
      const token = field(payload, "token");
      const gone = typeof path === "string" ? path : token ? undefined : referencesIn(draft).at(-1);
      if (gone === undefined) {
        const model =
          typeof token === "string" ? token : modelsIn(draft.text, namedModels()).at(-1)?.token;
        if (model === undefined) return draft;
        return { ...draft, text: draft.text.replace(`${model} `, "").replace(model, "") };
      }
      return {
        ...draft,
        references: (draft.references ?? []).filter((candidate) => candidate !== gone),
        text: draft.text.replace(`@${gone} `, "").replace(`@${gone}`, ""),
      };
    });
  };

  // ── $EDITOR ──────────────────────────────────────────────────────────────

  const editInEditor = () => {
    const key = target();
    if (!key) return;
    const original = draftFor(key).text;
    void track(
      (async () => {
        let dir: string | null = null;
        try {
          dir = await NodeFSP.mkdtemp(NodePath.join(NodeOS.tmpdir(), "hal-c2-prompt-"));
          const file = NodePath.join(dir, "prompt.md");
          await NodeFSP.writeFile(file, original, "utf8");
          await options.runEditor(resolveEditorCommand(options.env), file);
          const edited = normalizeEditedPrompt(await NodeFSP.readFile(file, "utf8"));
          const slots = Math.max(
            0,
            PROVIDER_SEND_TURN_MAX_ATTACHMENTS - attachmentCount(draftFor(key)),
          );
          const lines = findPromptImagePathLines(
            edited,
            composerCwd(),
            options.homeDir,
            client.hostPlatform,
          ).slice(0, slots);
          const replaced = new Map<number, string>();
          for (const line of lines) {
            const pasted = extractPastedImagePath(
              line.text,
              composerCwd(),
              options.homeDir,
              client.hostPlatform,
            );
            if (pasted && (await loadImage(key, pasted.imagePath))) {
              replaced.set(line.lineIndex, pasted.remainingText);
            }
          }
          const prompt = normalizeEditedPrompt(
            replacePromptLines(edited, replaced)
              .split("\n")
              .filter((line, index) => !(replaced.has(index) && line.trim().length === 0))
              .join("\n"),
          );
          setDraft(key, (draft) => ({ ...draft, text: prompt }));
          store.setStatus(
            replaced.size > 0
              ? `Prompt updated; attached ${replaced.size} image path${replaced.size === 1 ? "" : "s"}.`
              : "Prompt updated from $EDITOR.",
            "success",
          );
        } catch {
          store.setStatus("Could not open $EDITOR.", "error");
        } finally {
          if (dir) await NodeFSP.rm(dir, { recursive: true, force: true }).catch(() => {});
        }
      })(),
    );
  };

  // ── Select overlay ───────────────────────────────────────────────────────

  const choose = (index: number) => {
    const current = picker;
    if (!current) return;
    const option = current.options[index];
    if (option === undefined || option.disabled) return;
    const { value } = option;
    // The model picker's "Show more" row stays open on itself.
    if (current.kind === "model") {
      const { legacy, hiddenModels, updateOf } = JSON.parse(value) as {
        legacy?: string;
        hiddenModels?: boolean;
        updateOf?: string;
      };
      if (updateOf !== undefined) {
        closePicker();
        options.openProvider?.(updateOf);
        return;
      }
      if (legacy !== undefined) {
        toggleLegacyModels(legacy);
        return;
      }
      if (hiddenModels === true) {
        toggleHiddenModels();
        return;
      }
    }
    closePicker();
    switch (current.kind) {
      case "model": {
        const parsed = JSON.parse(value) as { instanceId: string; model: string };
        setModel(parsed.instanceId, parsed.model);
        return;
      }
      case "reasoning": {
        const parsed = JSON.parse(value) as { descriptorId: string; choiceId: string };
        setOption(parsed.descriptorId, parsed.choiceId);
        return;
      }
      case "runtime":
        setRuntimeMode(value as RuntimeMode);
        return;
      case "workspace":
        setWorkspaceMode(value as NewThreadWorkspaceMode);
        return;
      case "project-scope":
        setProjectScope(scopeOf(value));
        return;
      case "branch":
      case "choice":
        current.request?.onChoose(value);
        return;
    }
  };

  const move = (delta: number) => {
    if (!picker || picker.options.length === 0) return;
    const count = picker.options.length;
    // Step over what cannot be chosen; a list with nothing to choose stays put.
    let index = picker.index;
    for (let step = 0; step < count; step += 1) {
      index = (index + delta + count) % count;
      if (!picker.options[index]?.disabled) break;
    }
    picker = { ...picker, index, detailFrom: 0 };
    publish();
  };

  // ── Store sync ───────────────────────────────────────────────────────────

  /** A new-thread draft kept from before takes the prompt once the threads are here. */
  const resumeNewThread = (originKey: string) => {
    if (!newDraft) return;
    newDraft = { ...newDraft, originKey };
    const project = projects().find((candidate) => candidate.id === newDraft?.projectId);
    client.viewProject(project?.id ?? null);
    if (project) void loadRefs(newDraft.draftId, project.id, project.workspaceRoot);
    if (project?.machineId) {
      newDraft = { ...newDraft, providersThere: null };
      askProviders(newDraft.draftId, project);
    }
    if (options.mode() === "compose") options.setMode("newThread");
    options.onDraftChange?.();
  };

  const sync = () => {
    const current = store.getState();
    const key = selectionKey(current.selection);
    if (newDraft?.originKey === null) {
      if (current.selection) resumeNewThread(key);
    } else if (newDraft && newDraft.originKey !== key) {
      // The user went elsewhere: the draft closes. When the row it was opened from only
      // left the list (a project's first thread arrived), it stays.
      if (current.movedByList) newDraft = { ...newDraft, originKey: key };
      else leaveNewThread();
    }
    leaveRemovedProject();
    const detail = selectedDetail();
    if (detail && interactionOverrides.get(detail.id) === detail.interactionMode)
      interactionOverrides.delete(detail.id);
    settlePick(detail);
    endVanishedEdit(detail);
    settleFallbacks();
    projectsChanged();
    settleSends();
    publish();
  };

  const dispatch = (action: string, payload?: unknown): boolean => {
    switch (action) {
      case "composer.text.set": {
        const text = field(payload, "text");
        if (typeof text !== "string") return true;
        const key = target();
        const before = draftFor(key).text;
        const named = key && !drafts.has(key) ? erased.get(key) : undefined;
        setDraft(key, (draft) => ({ ...named, ...draft, text }));
        const trigger = typedTrigger(before, text);
        if (trigger) openTriggerPicker(trigger);
        return true;
      }
      case "composer.reference.remove":
        removeReference(payload);
        return true;
      case "composer.context.remove": {
        const id = field(payload, "id");
        setDraft(target(), (draft) => ({
          ...draft,
          contexts:
            typeof id === "string"
              ? (draft.contexts ?? []).filter((record) => record.contextId !== id)
              : (draft.contexts ?? []).slice(0, -1),
        }));
        return true;
      }
      case "composer.citation.remove": {
        // A palette run has no id: it drops the last chip.
        const id = field(payload, "id") ?? draftFor(target()).citations?.at(-1)?.id;
        setDraft(target(), (draft) => ({
          ...draft,
          citations: (draft.citations ?? []).filter((entry) => entry.id !== id),
        }));
        return true;
      }
      case "composer.history.previous":
        return recallPrompt("previous");
      case "composer.history.next":
        return recallPrompt("next");
      case "composer.submit": {
        const page = openPage();
        if (waitsForImage()) return true;
        const draft = draftFor(target());
        const typed = draft.text.trim();
        const alone = !draft.editing && !holdsAnything({ ...draft, text: "" });
        if (alone && typed.startsWith("/") && switchMode(typed.slice(1))) return true;
        if (newDraft) submitNewThread();
        else if (page) submitPage(page);
        else sendReply();
        return true;
      }
      case START_SIDE_CHAT: {
        const detail = newDraft || openPage() ? null : selectedDetail();
        if (!detail) store.setStatus("Open a thread to start a side chat beside it.", "info");
        else if (options.offline?.()) store.setStatus("Not started: not connected.", "error");
        else askBeside(detail, EMPTY_DRAFT, null);
        return true;
      }
      case "composer.submit.queue": {
        // The palette's "Queue message": only while a turn runs on the open thread.
        const detail = selectedDetail();
        if (newDraft || openPage() || !detail || !isWorking(detail)) return true;
        if (!waitsForImage()) sendReply("queue");
        return true;
      }
      case SEND_AND_START_NEW: {
        // What was sent goes on behind a fresh draft in the same project, and comes back to its
        // own prompt if it fails. What is no message to the thread ("/usage-limits") stays here.
        if (openPage() || waitsForImage()) return true;
        const projectId = newDraft?.projectId ?? selectedDetail()?.projectId;
        if (newDraft) submitNewThread();
        const sent = newDraft ? newDraft.sending : sendReply();
        if (sent && projectId) openNewThread({ projectKey: projectKey(projectId) }, EMPTY_DRAFT);
        return true;
      }
      case "composer.page.ask": {
        // An ask started from the page's keys, menu or palette keeps what was written.
        const page = openPage();
        if (!page) return true;
        setDraft(page.key, (draft) => ({
          ...draft,
          text: /^@agent(\s|$)/i.test(draft.text) ? draft.text : `@agent ${draft.text}`,
        }));
        options.onTextCompleted?.(draftFor(page.key).text);
        return true;
      }
      case "composer.escape":
        escape();
        return true;
      case "composer.interrupt":
        interrupt();
        return true;
      case "composer.stash":
        return stash("stash");
      case "composer.stash.menu":
        return stash("restore");
      case "composer.stash.delete":
        return stash("delete");
      case "composer.queue.resume":
        resumeQueue();
        return true;
      case "composer.queue.sendNow":
        queuedAction(payload, "now");
        return true;
      case "composer.queue.remove":
        queuedAction(payload, "remove");
        return true;
      case "composer.queue.edit":
        queuedAction(payload, "edit");
        return true;
      case "composer.queue.cancelEdit":
        cancelQueuedEdit();
        return true;
      case "composer.forceStop":
        forceStop();
        return true;
      case "composer.run.resume":
        resumeRun(payload);
        return true;
      case "composer.fallback.useDefault":
        useFallbackDefault();
        return true;
      case "composer.fallback.dismiss":
        dismissFallback();
        return true;
      case CLEAR_GOAL:
        goalCommand("clear");
        return true;
      case RESUME_GOAL:
        goalCommand("resume");
        return true;
      case "composer.compactFirst.toggle":
        toggleCompactFirst();
        return true;
      case "composer.fresh.dismiss":
        dismissFresh();
        return true;
      case "composer.notice.allowHost":
        allowHost();
        return true;
      case "composer.paste": {
        const bytes = field(payload, "bytes");
        const mimeType = field(payload, "mimeType");
        if (
          bytes instanceof Uint8Array &&
          typeof mimeType === "string" &&
          mimeType.startsWith("image/")
        ) {
          pasteBytes(bytes, mimeType);
          return true;
        }
        const text = field(payload, "text");
        if (typeof text !== "string") return false;
        const copied = options.copiedImages?.(text);
        if (!copied) return pasteThread(text) || pastePath(text);
        pasteCopied(copied);
        return true;
      }
      case "composer.attach": {
        const path = field(payload, "path");
        if (typeof path === "string") attach(path);
        // The palette's "Attach a file" has no path yet.
        else
          options.ask?.({
            label: "Attach a file",
            placeholder: "Its path on this machine",
            onSubmit: (text) => attach(text.trim()),
          });
        return true;
      }
      case "composer.attachment.retry":
        retryUploads(field(payload, "id"));
        return true;
      case "composer.outgoing.takeBack":
        takeBack(selectedDetail()?.id, field(payload, "id"));
        return true;
      case "composer.attachment.remove":
        removeAttachment(field(payload, "id"));
        return true;
      case "composer.grow":
      case "composer.shrink":
        rowsOverride = Math.min(
          COMPOSER_MAX_EDITOR_ROWS,
          Math.max(
            1,
            (rowsOverride ?? autoRows(draftFor(target()).text)) +
              (action === "composer.grow" ? 1 : -1),
          ),
        );
        publish();
        return true;
      case "composer.editor.open":
        editInEditor();
        return true;
      case "composer.list.indent":
        return options.editAtCursor?.(nestItem) ?? false;
      case "composer.list.newLine":
        return options.editAtCursor?.(newLineInList) ?? false;
      case "composer.list.outdent":
        return options.editAtCursor?.(liftItem) ?? false;
      case "composer.interactionMode.toggle":
        toggleInteractionMode();
        return true;
      case "composer.interactionMode.set": {
        const mode = field(payload, "mode");
        if (mode === "plan" || mode === "default") setInteractionMode(mode);
        return true;
      }
      case "composer.runtimeMode.set":
        setRuntimeMode(field(payload, "mode") as RuntimeMode);
        return true;
      case "composer.model.select": {
        const instanceId = field(payload, "instanceId");
        const model = field(payload, "model");
        if (typeof instanceId === "string" && typeof model === "string") {
          const known = modelOptions.some(
            (option) => option.instanceId === instanceId && option.model === model,
          );
          if (known) setModel(instanceId, model);
          else
            void loadModels().then(
              () => setModel(instanceId, model),
              () => {},
            );
        }
        return true;
      }
      case "composer.option.set": {
        const id = field(payload, "id");
        const value = field(payload, "value");
        if (typeof id === "string" && (typeof value === "string" || typeof value === "boolean")) {
          setOption(id, value);
        }
        return true;
      }
      case "composer.modelPicker.toggle":
        openModelPicker();
        return true;
      case "composer.effortPicker.toggle":
        // The compact footer shows no option controls: one menu holds them all.
        if (composerSurfaceWidth(options.chatWidth()) < COMPACT_SURFACE_WIDTH) openOptionsPicker();
        else openReasoningPicker();
        return true;
      case "composer.optionsPicker.toggle":
        openOptionsPicker();
        return true;
      case "composer.increaseEffort":
        stepEffort(1);
        return true;
      case "composer.decreaseEffort":
        stepEffort(-1);
        return true;
      case "composer.providers.reload":
        void loadModels().then(
          () => refreshModelPicker(),
          () => {},
        );
        void track(
          client.getServerConfig().then(
            (config) => {
              readConfig(config);
              relistModels();
              refreshModelPicker();
              publish();
            },
            () => {},
          ),
        );
        return true;
      // The MC pushed its providers: the models, the open picker and the notice follow.
      case "composer.providers.changed":
        if (Array.isArray(payload)) {
          providers = payload as ReadonlyArray<ServerProvider>;
          providersPushed = true;
          listedModels = flattenModelOptions(providers);
          relistModels();
          refreshModelPicker();
          publish();
        }
        return true;
      // The MC pushed new settings: the defaults and the sandbox chip follow.
      case "composer.settings.changed":
        if (payload && typeof payload === "object") {
          settings = payload as ServerSettings;
          relistModels();
          refreshModelPicker();
          publish();
        }
        return true;
      case "composer.runtimePicker.toggle":
        openRuntimePicker();
        return true;
      case "composer.workspacePicker.toggle":
        openWorkspacePicker();
        return true;
      case "composer.branchPicker.toggle":
        openBranchPicker();
        return true;
      case "composer.projectPicker.toggle":
        openProjectPicker();
        return true;
      case "sidebar.scopePicker.toggle":
        openProjectScopePicker();
        return true;
      case "newThread.workspaceMode": {
        const mode = field(payload, "mode");
        if (mode === "current" || mode === "new-worktree") setWorkspaceMode(mode);
        return true;
      }
      case "newThread.branch": {
        const name = field(payload, "name");
        if (typeof name === "string") selectBranch(name);
        return true;
      }
      case "thread.new":
        openNewThread(payload);
        return true;
      case "newThread.submit": {
        // The first message may come with the action (a form field) or from the prompt.
        const message = field(payload, "message");
        if (newDraft && typeof message === "string") {
          setDraft(NEW_TARGET, (draft) => ({ ...draft, text: message }));
        }
        submitNewThread();
        return true;
      }
      case "newThread.cancel":
        leaveNewThread();
        return true;
      // A draft in the thread list; without an id, the one that waited longest.
      case "newThread.open": {
        const id = field(payload, "draftId");
        openWaiting(
          typeof id === "string" ? waiting.find(({ draft }) => draft.draftId === id) : waiting[0],
        );
        return true;
      }
      case "select.next":
        move(1);
        return true;
      case "select.previous":
        move(-1);
        return true;
      // Declined when the detail fits, or there is none.
      case "select.detail.pageUp":
        return scrollDetail(-1);
      case "select.detail.pageDown":
        return scrollDetail(1);
      case "select.confirm":
        choose(picker?.index ?? 0);
        return true;
      case "select.choose": {
        const index = field(payload, "index");
        if (typeof index === "number") choose(index);
        return true;
      }

      case "select.close":
        closePicker();
        return true;
      // Declined in any other picker, so a search field still takes the space.
      case "select.toggle":
        return toggleProjectScope();
      case "select.pin": {
        const pin = highlightedPin(picker);
        pin?.run();
        return pin !== null;
      }
      // Declined off a model row, so the chord reaches the focused field.
      case "select.favorite":
        return changeModelPreference("favorite");
      case "select.hide":
        return changeModelPreference("hidden");
      case "select.query.set": {
        const query = field(payload, "query");
        if (typeof query === "string") {
          if (picker?.kind === "model") searchModels(query);
          else searchMenu(query);
        }
        return true;
      }
      default:
        return false;
    }
  };

  // Startup: models for the footer, settings for new-thread defaults.
  void loadModels().catch(() => {});
  void track(
    client.getServerConfig().then(
      (config) => {
        readConfig(config);
        relistModels();
        publish();
      },
      () => {},
    ),
  );

  return {
    dispatch,
    ownChangesSettled: (threadId) => ownChangesSettled(threadId as ThreadKey),
    addContext: (record) => {
      // A page has no terminal, diff or replies to quote.
      if (newDraft || openPage() || !selectedDetail()) return false;
      setDraft(target(), (draft) => ({
        ...draft,
        contexts: [...(draft.contexts ?? []), record],
      }));
      return true;
    },
    addCitation: (citation) => {
      if (newDraft || openPage() || !selectedDetail()) return false;
      setDraft(target(), (draft) => ({
        ...draft,
        citations: [...(draft.citations ?? []), { id: nextCitationId(), citation }],
      }));
      return true;
    },
    citations: () => draftFor(target()).citations ?? [],
    commentCitation: (id, comment) =>
      setDraft(target(), (draft) => ({
        ...draft,
        citations: (draft.citations ?? []).map((entry) => {
          if (entry.id !== id) return entry;
          const { comment: _old, ...rest } = entry.citation;
          return { id, citation: comment === "" ? rest : { ...rest, comment } };
        }),
      })),
    closeMenu: (title) => {
      if (picker?.kind === "choice" && (title === undefined || picker.title === title))
        closePicker();
    },
    kept: () => {
      // The MC may have a message it was asked to take: that one is asked about again. Any
      // other would not be sent once this composer is gone: it is a draft again.
      const back = new Map(drafts);
      let draft = newDraft;
      const aside = [...waiting];
      const asked = ({ sent }: Pick<UnsettledSend, "sent">) =>
        sent.kind === "reply" ? sent.held.asked !== undefined : sent.asked;
      const without = (key: string, content: DraftContent) => {
        const rest = withoutSent(back.get(key) ?? EMPTY_DRAFT, content);
        if (isBlank(rest)) back.delete(key);
        else back.set(key, rest);
      };
      const maybeSent: UnsettledSend[] = [...unsettled];
      const keep = (sent: UnsettledSend["sent"]) => {
        const files = (sent.content.files ?? []).map(
          ({ id }) => [id, uploads.status(id)!] as const,
        );
        const machine =
          sent.kind === "reply" ? threadMachine(sent.to.id) : (files[0]?.[1].place ?? null);
        maybeSent.push({
          sent,
          uploads: new Map(files),
          machine: awayOn(machine),
        });
      };
      if (direct && asked({ sent: direct })) {
        keep(direct);
        without(direct.key, direct.content);
      }
      for (const { id, lane, content } of uploads.outgoing().toReversed()) {
        const sent = onTheWay.get(id)!;
        const shown = sent.kind === "thread" && sent.draft.draftId === newDraft?.draftId;
        if (asked({ sent })) {
          keep(sent);
          if (!shown) continue;
          // What was written in its draft since is the next one's.
          without(NEW_TARGET, content);
          const rest = back.get(NEW_TARGET);
          if (rest) aside.push({ draft: newDraft!, content: rest });
          back.delete(NEW_TARGET);
          draft = null;
        } else if (sent.kind === "thread") {
          if (!shown) aside.push({ draft: sent.draft, content });
        } else {
          const key = threadTarget(lane);
          const current = back.get(key) ?? EMPTY_DRAFT;
          back.set(key, current.editing ? giveTo(current, content) : mergeDrafts(content, current));
        }
      }
      return { drafts: back, newDraft: draft, waiting: aside, unsettled: maybeSent };
    },
    uploads,
    outgoing: (threadId) =>
      uploads
        .outgoing()
        .filter(({ lane }) => lane === threadId)
        .map(({ id, content, sending: gone }, at) => {
          const there = (content.files ?? []).filter(
            (file) => uploads.status(file.id)?.phase !== "done",
          );
          return {
            id,
            text: messageOf(content).text,
            note: gone
              ? "Sending…"
              : there.length > 0
                ? `⇡ Uploading ${there.map(({ name }) => printable(name)).join(", ")}…`
                : at > 0
                  ? "Waiting for the message before it…"
                  : "Waiting to be sent…",
            canTakeBack: !gone,
            attachments: sendingAttachments(id, content),
          };
        }),
    sending: () => replyPending || creating > 0 || uploads.outgoing().length > 0,
    mustAnswer: () => creating > 0 || savingEdits.size > 0 || (replyPending && direct === null),
    draft: () =>
      newDraft
        ? {
            draftId: newDraft.draftId,
            projectId: newDraft.projectId,
            hasContent: drafts.has(NEW_TARGET),
            threadId: (newDraft.sending && newDraft.threadId) || null,
          }
        : null,
    waitingDrafts: () =>
      waiting.map(({ draft, content }) => ({
        draftId: draft.draftId,
        projectId: projects().some(({ id }) => id === draft.projectId) ? draft.projectId : null,
        label: printable(content.text.trim().split("\n")[0]!) || "New thread",
      })),
    giveBack: (threadId, text, records, files = []) =>
      setDraft(threadTarget(threadId), (draft) =>
        giveTo(draft, { text, images: [], contexts: records, files }),
      ),
    // An MC that does not say (`resumesStoppedTurns` absent) is asked, and answers itself.
    agentName: (instanceId) => {
      const provider = providers.find((candidate) => candidate.instanceId === instanceId);
      return provider && providerName(provider);
    },
    accountName: (instanceId) => {
      const account = providers.find((candidate) => candidate.instanceId === instanceId);
      if (!account) return null;
      if (providers.filter(({ driver }) => driver === account.driver).length < 2) return null;
      // One named by its email goes by its id: the email is hidden here.
      const name = [providerName(account), account.instanceId].find((each) => !each.includes("@"));
      return name === undefined ? null : plainLines(name);
    },
    modelLabel: (reference) => {
      const model = namedModels().get(reference);
      return model ? modelChip(model) : null;
    },
    handsOff,
    answerTyped: (before, answer) => {
      if (typedTrigger(before, answer.text() ?? "") === "$") openTriggerPicker("$", answer);
    },
    offersSkill: (name) => {
      const entry = activeProvider();
      return (
        entry !== undefined &&
        (providerInFolder(entry, skillsCwd()).skills ?? []).some(
          (skill) => skill.enabled && skill.name === name,
        )
      );
    },
    cannotResume: (instanceId) =>
      providers.some(
        (provider) => provider.instanceId === instanceId && provider.resumesStoppedTurns === false,
      ),
    rewind: {
      forgetsHistory: (instanceId) =>
        providers.some(
          (provider) =>
            provider.instanceId === instanceId && provider.supportsConversationRollback === false,
        ),
      pending: () => imageLoads.size > 0,
      attachments: (threadId) => attachmentCount(draftFor(threadTarget(threadId))),
      restore: async (threadId, prompt, images) => {
        const key = threadTarget(threadId);
        const give = (given: DraftContent) => setDraft(key, (draft) => giveTo(draft, given));
        give({ ...withoutFileLinks(prompt), images: [] });
        // The user goes on after the prompt that came back, not in front of it.
        if (key === target()) options.onTextCompleted?.(draftFor(key).text);
        const loads = images.map(() => startImageLoad(key));
        for (const [at, file] of images.entries()) {
          try {
            const { name, mimeType, bytes } = file;
            give({
              text: "",
              images: [await prepareComposerImageBytes(name, mimeType, bytes, decode)],
            });
          } catch (error) {
            store.setStatus(`${file.name}: ${errorText(error)}`, "warning");
          } finally {
            loads[at]!.end();
          }
        }
      },
    },
    forgetThread,
    sync,
    relayout: publish,
    chromeRows: (overlay) =>
      4 +
      (overlay.oneLine || overlay.popover ? 0 : chromeParts.question) +
      (overlay.oneLine ? 0 : chromeParts.attachments) +
      (overlay.oneLine ? 0 : chromeParts.compact) +
      (overlay.oneLine ? 0 : chromeParts.notice) +
      (overlay.oneLine ? 0 : chromeParts.references) +
      chromeParts.context,
    pickerRows,
    pick,
    idle: async () => {
      while (inflight.size > 0) await Promise.allSettled(inflight);
    },
    context: () => {
      const detail = selectedDetail();
      const page = openPage();
      const spent = fallbackNotice(activeModel());
      const answerFiles = options.question?.()?.files ?? [];
      const asked = detail && !newDraft && !page ? childRequestOf(detail.id) : undefined;
      return {
        fallbackFor: spent ? newThreadModelLabel(spent.model) : null,
        startsFresh: startsFresh(target()),
        compactChoice:
          compactChip() === null
            ? null
            : keepsHistory.has(target()!)
              ? "Compact before the next message"
              : "Keep the full history for the next message",
        goal: goalControls(newDraft || page ? null : detail),
        newDraft: newDraft !== null,
        waitingDraft: waiting.length > 0,
        page: page !== null,
        workspaceMode: newDraft?.workspaceMode ?? null,
        threadId: detail?.id ?? null,
        running: !newDraft && !page && !!detail && isWorking(detail),
        stoppable: page
          ? page.agentActive
          : !!detail && (isWorking(detail) || (!newDraft && leftRunning(detail))),
        childRequestKey: asked ? threadKey(asked.threadId) : null,
        editingQueued: draftFor(target()).editing !== undefined,
        interactionMode: newDraft
          ? newDraft.interactionMode
          : page
            ? pageInteraction(page)
            : detail
              ? threadInteraction(detail)
              : "default",
        attachmentCount: attachmentCount(draftFor(target())) + answerFiles.length,
        failedUploads: [...(draftFor(target()).files ?? []), ...answerFiles].filter(
          ({ id }) => uploads.status(id)?.phase === "failed",
        ).length,
        canTakeBack: uploads
          .outgoing()
          .some(({ lane, sending: gone }) => lane === detail?.id && !gone),
        referenceCount:
          referencesIn(draftFor(target())).length +
          modelsIn(draftFor(target()).text, namedModels()).length,
      };
    },
  };
}
