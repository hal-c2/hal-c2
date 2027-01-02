import * as NodeFSP from "node:fs/promises";
import * as NodeOS from "node:os";

import {
  PROVIDER_SEND_TURN_MAX_ATTACHMENTS,
  PROVIDER_SEND_TURN_MAX_IMAGE_BYTES,
  ThreadId,
} from "@hal-c2/contracts";
import { projectScriptRuntimeEnv } from "@hal-c2/shared/projectScripts";
import { createComputed, createPropertyMap, createRoot, type PropertyMap } from "opentui-qml";

import { filesOnMachine } from "../clusterClient.ts";
import type { TuiClient, TuiConnectionPhase } from "../connection.ts";
import {
  listedAs,
  projectLabel,
  type TuiProjectShell,
  type TuiQueuedMessage,
  type TuiThreadExtras,
} from "../orchestrationV2Adapter.ts";
import type { ImageDecoder } from "../composerAttachments.ts";
import type { Environments } from "../environments.ts";
import { resolveSidebarListViewport } from "../layout.ts";
import { limitedRun } from "../limitedThread.ts";
import {
  buildRows,
  isCard,
  nextSidebarRefreshAt,
  SIDEBAR_SETTLED_SECTION_ID,
} from "../sidebar.logic.ts";
import {
  chordHint,
  effectiveChord,
  keyed,
  KEYMAP_PARITY,
  type KeyBindingGroup,
  type KeymapLayer,
  keyNameOf,
  liveGroups,
  reboundLayers,
  type KeyNameOf,
} from "../keymap.ts";
import { PROJECT_ACTION_RUN_PREFIX } from "../projectActions.ts";
import type { EditorCommand } from "../promptEditor.ts";
import { latestActionableProposedPlan } from "../proposedPlan.ts";
import {
  createStore,
  saidFor,
  shellSummary,
  soleProjectScope,
  type StatusKind,
  type StoreState,
} from "../store.ts";
import { setNerdFont } from "../icons.ts";
import {
  COLOUR_THEME_CHOICES,
  currentColourTheme,
  setColourTheme,
  THEME,
  type ColourThemeId,
} from "../theme.ts";
import { terminalColours, type OuterColours } from "../terminalColours.ts";
import { memoryColourTheme, type ColourThemeStore } from "./colourThemeSetting.ts";
import { revertableCheckpoints } from "../timeline.ts";
import { createAddProjectController } from "./addProjectState.ts";
import { createAsk } from "./askState.ts";
import { showsCommits } from "./features/commits.ts";
import { createFeatures, type FeatureOptions } from "./features/index.ts";
import { createClientActivity } from "./clientActivity.ts";
import { withFreshRefs } from "./freshRefs.ts";
import { createClusterController, NO_CLUSTER_STATE, switchable } from "./clusterState.ts";
import { createComposer, type KeptDrafts } from "./composerState.ts";
import { createCopiedImages } from "./copiedImages.ts";
import type { LocalFile } from "./uploads.ts";
import { detailCommands } from "./detailCommands.ts";
import { memoryMutedThreads, type MutedThreadsStore } from "./mutedThreads.ts";
import type { EditPrompt } from "./promptLists.ts";
import type { PromptStashStore } from "./promptStash.ts";
import type { SpaceDraftStore } from "./spaceDraftStore.ts";
import { memoryUsageView, type UsageViewStore } from "./usageViewSetting.ts";
import type { PreferredEditorStore } from "./preferredEditorSetting.ts";
import { memoryTimestampFormat, type TimestampFormatStore } from "./timestampFormatSetting.ts";
import {
  EFFORT_DISPLAY_LABELS,
  EFFORT_DISPLAYS,
  memoryEffortDisplay,
  type EffortDisplayStore,
} from "./effortDisplaySetting.ts";
import type { ProjectFilterStore } from "./projectFilterSetting.ts";
import type { ProjectFoldersStore } from "./projectFoldersSetting.ts";
import { memoryWorkingSection, type WorkingSectionStore } from "./workingSectionSetting.ts";
import { createAgentSetup, type AgentSetup } from "./agentSetup.ts";
import { memoryWelcome, type WelcomeStore } from "./welcomeSetting.ts";
import { TIMESTAMP_FORMAT_LABELS, TIMESTAMP_FORMATS } from "../timestampFormat.ts";
import { createFilesController, type TuiFilesState } from "./filesState.ts";
import { createCodeColours } from "./codeColours.ts";
import { hostPluginOff } from "./hostPlugins.ts";
import { createMachineFacts } from "./machineFacts.ts";
import { createWorktreeStates } from "./worktreeStates.ts";
import { createMermaidDiagrams } from "./mermaidDiagrams.ts";
import { threadWait } from "./spaceAgentLine.ts";
import { openFileTitle } from "./spaceFileKinds.ts";
import { createSpaceController } from "./spaceState.ts";
import {
  buildTuiLayoutState,
  composerSurfaceWidth,
  type TuiLayoutState,
  type TuiMode,
  type TuiSize,
} from "./layoutState.ts";
import { createPalette, type PaletteCommand } from "./paletteState.ts";
import { createPluginCatalog, type PluginCatalogOptions } from "./pluginCatalog.ts";
import type { PluginPort, PluginStore, TuiPluginsState } from "./plugins.ts";
import { createPluginParts, NO_PLUGIN_EXTRAS, NO_PLUGIN_TABS } from "./pluginParts.ts";
import { forgettingDeletedThreads } from "./deletedThreads.ts";
import {
  hidingTaggedThreads,
  mayShow,
  namingChange,
  NOT_SHOWN,
  sayable,
  wholeShell,
} from "./hiddenThreads.ts";
import { leavingOutRemovedProjects } from "./removedProjects.ts";
import { registerSettingsSections } from "./sections/index.ts";
import { effectiveScopes } from "./sections/secrets.ts";
import { createMachineList } from "./sections/shared.ts";
import { createVisits } from "./visits.ts";
import { createUpdateNotice } from "./sections/updates.ts";
import {
  createSettingsSections,
  NO_SETTINGS_SECTION,
  type SettingsSections,
} from "./settingsSections.ts";
import { buildTuiSettingsState } from "./settingsState.ts";
import { buildTuiSidebarState, idFromKey, projectKey, threadKey } from "./sidebarState.ts";
import { createSideChats, SIDE_CHAT_PANE } from "./sideChats.ts";
import { createSourceControl, SOURCE_CONTROL_PANEL } from "./sourceControl.ts";
import { AGENTS_PANEL, createAgentsPanel } from "./agentsPanel.ts";
import { createHeavyRuns } from "./heavyRuns.ts";
import { buildStatusRow } from "./statusState.ts";
import {
  createTerminalController,
  type TerminalScrollAction,
  type TerminalThread,
} from "./terminalState.ts";
import { createLoadBalancingController } from "./loadBalancingState.ts";
import { explainingRefusals } from "./refusals.ts";
import { createStatusLog } from "./statusLog.ts";
import { createMoveController } from "./moveState.ts";
import {
  checkoutsOf,
  organizeActions,
  organizeProjects,
  type ProjectPinning,
} from "./projectCheckouts.ts";
import { createThreadActions } from "./threadActions.ts";
import { createTuiTheme, tuiThemeState, type TuiTheme } from "./theme.ts";
import type { TuiGitState } from "./gitState.ts";
import { createMcClock } from "./mcClock.ts";
import { createThreadFind, type ThreadFind } from "./threadFind.ts";
import { createThreadView, type HeldAnswers } from "./threadView.ts";
import type { CellPixels } from "./timelineState.ts";
import type { InlineImageProtocol, InlineImageTransport } from "../terminalGraphics.ts";

/** Published under `status`: the one-line status message and its tone. */
export interface TuiStatusState {
  readonly kind: StatusKind;
  readonly text: string;
}

/** Published under `page`: what the main area shows. */
export type TuiPageState =
  | { readonly kind: "none" }
  | {
      /** A new-thread draft: the conversation pane is empty and the composer holds the draft. */
      readonly kind: "draft";
      readonly draftId: string;
      /** Null while there is no project to start the thread in. */
      readonly projectKey: string | null;
      readonly projectTitle: string | null;
    }
  | {
      readonly kind: "thread";
      readonly key: string;
      readonly threadId: string;
      readonly title: string;
      readonly projectTitle: string | null;
    };

/** Published under `connection`: how the client reaches its environment. */
export interface TuiConnectionState {
  readonly state: TuiConnectionPhase;
}

/**
 * Published under `problems`: what the QML runtime reported (plugin load,
 * setup and render failures, bad keymap entries, config warnings), newest last.
 */
export interface TuiProblem {
  readonly level: "error" | "warning";
  readonly message: string;
  /** The runtime's context: `plugin "clock" (render, slot "statusbar")`, `plugin directory "…"`. */
  readonly where: string | null;
}

export interface TuiShellSingleton {
  readonly state: PropertyMap;
  /** True when the host handled the action (a paste the prompt must not insert). */
  readonly dispatch: (action: string, payload?: unknown) => boolean;
}

/** What the user wrote in an environment and has not sent, while the client is on another one. */
export interface KeptText {
  readonly composer: KeptDrafts;
  readonly answers: HeldAnswers;
}

export interface HostOptions {
  readonly client: TuiClient;
  /** The environments the client can switch to; without them Settings has no Environments page. */
  readonly environments?: Environments;
  /** What `Host.kept` gave when the client last left this environment. */
  readonly kept?: KeptText | undefined;
  readonly size: TuiSize;
  /** `app.quit`: the entry tears the renderer down. */
  readonly onQuit?: () => void;
  /** Diagnostics (unknown actions); the entry writes them to the TUI log. */
  readonly log: (message: string) => void;
  /** Clock for snooze partitioning; tests pin it. */
  readonly now?: () => string;
  /** The address this client reached the MC at; a site link is made on it. */
  readonly origin?: string | undefined;
  /** Put text on the system clipboard; false when the terminal cannot (OSC 52). */
  readonly copyToClipboard?: (text: string) => boolean;
  /** The colours of the user's own terminal, for what the theme leaves to it. */
  readonly outerColours?: () => OuterColours;
  /** `VISUAL` / `EDITOR` for Ctrl+G (default: the process environment). */
  readonly env?: { readonly VISUAL?: string | undefined; readonly EDITOR?: string | undefined };
  /** Expands `~` in pasted image paths (default: the user's home). */
  readonly homeDir?: string;
  /** Ctrl+G: run the editor on a file; the entry suspends the renderer around it. */
  readonly runEditor?: (command: EditorCommand, file: string) => Promise<void>;
  /** Read an image pasted as an absolute path on this machine. */
  readonly readLocalImage?: (path: string) => Promise<Uint8Array>;
  /** Open a file of this machine to upload it to the MC (default: from its disk). */
  readonly openLocalFile?: (path: string) => Promise<LocalFile>;
  /** Read a Markdown file on this machine to import it as a Space page (`~` expands). */
  readonly readLocalText?: (path: string) => Promise<string>;
  /** Read an image file on this machine to add it to a Space (`~` expands). */
  readonly readLocalBytes?: (path: string, maxBytes: number) => Promise<Uint8Array>;
  /** Decode attached images for their preview (default: `@hal-c2/opentui-image`). */
  readonly decodeImage?: ImageDecoder;
  /**
   * How inline images reach the terminal ("direct", or "tmux" passthrough);
   * null or absent: the terminal draws none and attachments stay text lines.
   */
  readonly inlineImages?: InlineImageTransport | null;
  /** The protocol those images are drawn with ("kitty" unless the terminal only has sixel). */
  readonly imageProtocol?: InlineImageProtocol | null;
  /** Pixel size of a terminal cell, when the terminal reported it (sizes images). */
  readonly cellPixels?: () => CellPixels | null;
  /** The approvals the last frame drew (`drawnAsks.ts`): only these can be approved. */
  readonly drawnAsks?: () => ReadonlySet<string> | null;
  /** Where this device keeps the threads whose alerts it muted (default: this run only). */
  readonly mutedThreads?: MutedThreadsStore;
  /** Where this device keeps how it writes times (default: this run only). */
  readonly timestampFormat?: TimestampFormatStore;
  /** Where this device keeps how the composer names the effort (default: this run only). */
  readonly effortDisplay?: EffortDisplayStore;
  /** Where this device keeps whether busy threads fold into the Working section (default: this run only). */
  readonly workingSection?: WorkingSectionStore;
  /** Whether this device has been through the Welcome page (default: it has). */
  readonly welcome?: WelcomeStore;
  /** Where this device keeps the projects the thread list is filtered to (default: this run only). */
  readonly projectFilter?: ProjectFilterStore;
  /** Where this device keeps whether threads list by project folder, and the closed ones (default: this run only). */
  readonly projectFolders?: ProjectFoldersStore;
  /** This device's colour theme; kept only for the run when absent. */
  readonly colourTheme?: ColourThemeStore;
  /** Where this device keeps the view the usage page was last set to (default: this run only). */
  readonly usageView?: UsageViewStore;
  /** Where this device keeps the editor files open in (default: this run only). */
  readonly preferredEditor?: PreferredEditorStore;
  /** Where this device keeps the Space pane's expanded project sections (default: this run only). */
  readonly projectSections?: MutedThreadsStore;
  /**
   * The HAL-C2 version this client shipped as. A server on an older one is
   * offered its update; without it no server is known to be behind.
   */
  readonly appVersion?: string | null;
  /** Where this device keeps the update notices it dismissed (default: this run only). */
  readonly dismissedUpdates?: MutedThreadsStore;
  /** Where this device keeps the fallback model notices it dismissed (default: this run only). */
  readonly dismissedFallbacks?: MutedThreadsStore;
  /** The prompts this device set aside; without it nothing can be stashed. */
  readonly promptStash?: PromptStashStore;
  /** The text typed on Spaces' pages no MC took; without it, it lasts as long as the client. */
  readonly spaceDrafts?: SpaceDraftStore;
  /** Sees every action dispatched, from QML, keymaps or the palette (tests, debugging). */
  readonly trace?: (action: string, payload: unknown) => void;
  /** Run `run` after `ms`, returning its cancel (default: setTimeout); tests fire it by hand. */
  readonly after?: (ms: number, run: () => void) => () => void;
  /** Warnings from before the host existed (keymap.json conflicts, missing plugin directories). */
  readonly startupWarnings?: ReadonlyArray<string>;
  /** keymap.json's entries, which the QML engine merges over the published layers. */
  readonly keymapOverrides?: Record<string, unknown> | undefined;
  /** Put the prompt's cursor after its text (see promptCursor.ts); runs once the text is set. */
  readonly promptCursorToEnd?: (text: string) => void;
  /** Pastes into the prompt at its cursor; returns the text ahead of it, null without a prompt. */
  readonly pasteAtPromptCursor?: (text: string) => string | null;
  /** Edits the prompt around its cursor; false when the edit has nothing to do there. */
  readonly editAtPromptCursor?: (edit: EditPrompt) => boolean;
  /** What the feature areas need from the entry (see features/index.ts). */
  readonly features?: FeatureOptions;
  /** Where this device keeps which plugins are turned off and where they came from. */
  readonly pluginStore?: PluginStore;
  /** Where downloaded plugin files are kept (the config directory's `plugins`). */
  readonly pluginDir?: string | null;
  /** Fetch a plugin file's text; `fetch` when absent. */
  readonly downloadPlugin?: PluginCatalogOptions["download"];
  /** Dev mode: tell the host when a loaded plugin's file is saved (see pluginCatalog.ts). */
  readonly watchPlugins?: PluginCatalogOptions["watch"];
}

/**
 * Published under `graphics`: the host's inline-image decision. Bricks draw
 * attachment previews with the Kitty protocol only when `inlineImages` is set;
 * "tmux" means the drawing goes through tmux passthrough to the outer terminal.
 */
export interface TuiGraphicsState {
  readonly inlineImages: InlineImageTransport | null;
  /** What the image bricks draw with: "kitty", or "sixel" on a terminal that only has that. */
  readonly protocol: InlineImageProtocol;
}

/** Published under `clock`: when the sidebar's next time boundary (a snooze wake) is due. */
export interface TuiClockState {
  /** Milliseconds until `clock.tick` should run; 0 when nothing is time-bound. */
  readonly refreshInMs: number;
}

async function readLocalImageFile(path: string): Promise<Uint8Array> {
  const stat = await NodeFSP.stat(path).catch(() => null);
  if (!stat?.isFile()) throw new Error("The pasted image path is not a file.");
  if (stat.size > PROVIDER_SEND_TURN_MAX_IMAGE_BYTES) {
    throw new Error("Image exceeds the 10MB attachment limit.");
  }
  return new Uint8Array(await NodeFSP.readFile(path));
}

async function openLocalFile(path: string): Promise<LocalFile> {
  const stat = await NodeFSP.stat(path);
  if (!stat.isFile()) throw new Error("not a file");
  return {
    sizeBytes: stat.size,
    mimeType: Bun.file(path).type.split(";")[0] || "application/octet-stream",
    read: async () => new Uint8Array(await NodeFSP.readFile(path)),
  };
}

export interface Host {
  readonly state: PropertyMap;
  readonly dispatch: (action: string, payload?: unknown) => boolean;
  /** Move keyboard focus (the input mode); overlays owned elsewhere call this. */
  readonly setMode: (mode: TuiMode) => void;
  /** Resolves when every request an action started has settled (tests wait on it). */
  readonly idle: () => Promise<void>;
  /** The terminal size changed (renderer "resize"). */
  readonly resize: (size: TuiSize) => void;
  /** QML singletons: `Shell.state.<key>`, `Shell.dispatch(action, payload)`, `Theme.*`. */
  readonly Shell: TuiShellSingleton;
  readonly Theme: TuiTheme;
  /** Settles once the server config (settlement support, new-thread defaults) has loaded or failed. */
  readonly ready: Promise<void>;
  /**
   * Resolves once client calls and terminal writes in flight (files, add
   * project, terminal) have landed and their state is published: the receipt
   * tests wait on.
   */
  readonly settled: () => Promise<void>;
  /** The QML engine is up: list its plugins and let `plugin.*` actions reach it. */
  readonly attachPlugins: (port: PluginPort) => void;
  /** A QML runtime error (`onError`): logged and published under `problems`. */
  readonly reportError: (error: unknown, where?: string) => void;
  /** A QML runtime or config warning (`onWarning`): logged and published under `problems`. */
  readonly reportWarning: (message: string) => void;
  /** The user's unsent text, for the host that takes over when the client comes back here. */
  readonly kept: () => KeptText;
  readonly destroy: () => void;
}

/** Problems kept for the user; older ones drop off. */
const MAX_PROBLEMS = 50;

/**
 * Actions that return false when they do not apply right now (an empty
 * recall, a chord for a panel that is not open): not unknown, not logged.
 */
const DECLINABLE_ACTIONS = new Set([
  "sideChat.switch",
  "git.log.dismiss",
  "composer.history.previous",
  "composer.history.next",
  "composer.stash",
  "composer.list.indent",
  "composer.list.newLine",
  "composer.list.outdent",
  "approval.approve",
  "approval.decline",
  "approval.reply",
  "approval.approveSession",
  "approval.cancel",
  "approval.previous",
  "approval.next",
  "plan.implement",
  "userInput.reopen",
  "userInput.toggle",
  "userInput.signIn.open",
  "userInput.reference",
  "userInput.card.show",
  "userInput.secret.paste",
  "timeline.code.wrapFocused",
  "timeline.code.panLeft",
  "timeline.code.panRight",
  "timeline.code.pan",
  "select.toggle",
  "select.pin",
  "palette.pin",
  "palette.submenu.leave",
  "sidebar.list.in",
  "sidebar.list.out",
  "sidebar.list.menu",
]);

const payloadField = (payload: unknown, field: string): unknown =>
  typeof payload === "object" && payload !== null
    ? (payload as Record<string, unknown>)[field]
    : undefined;

/**
 * The app side of the QML shell. The store owns data and server
 * subscriptions; the host adds the view state the bricks need (mode, size,
 * collapse) and republishes both as `Shell.state` keys. Bricks never own
 * state: they read keys and call `dispatch`.
 */
/** Actions that show something in the threads' place, which a plugin page hides. */
const SHOWN_WITH_THE_THREADS = new Set([
  "thread.open",
  "thread.new",
  "newThread.open",
  "section.open",
  "settings.open",
  "settings.importSessions",
  "settings.environments",
  "settings.loadBalancing",
  "files.open",
  "space.open",
  "flows.open",
  "rightPanel.open",
]);

export function createHost(given: HostOptions): Host {
  const copiedImages = createCopiedImages(
    given.client,
    (text) => given.copyToClipboard?.(text) === true,
  );
  // Every copy goes this way, so that one of text lets go of the images copied before it.
  const options: HostOptions = { ...given, copyToClipboard: copiedImages.copyText };
  const { log } = options;
  const client = forgettingDeletedThreads(
    hidingTaggedThreads(
      withFreshRefs(
        leavingOutRemovedProjects(
          explainingRefusals(options.client, (refusal) => statusLog.explain(refusal)),
        ),
      ),
    ),
    () => wholeShell(store.getState().shell)?.threads ?? [],
    (threadId) => {
      threadView.forgetThread(threadId);
      composer?.forgetThread(threadId);
      terminal.forgetThread(threadId);
    },
  );
  const now = options.now ?? (() => new Date().toISOString());
  const store = createStore(client, {
    now,
    ...(options.projectFilter ? { projectFilter: options.projectFilter } : {}),
    ...(options.projectFolders ? { projectFolders: options.projectFolders } : {}),
  });
  const workingSections = options.workingSection ?? memoryWorkingSection();
  const welcomes = options.welcome ?? memoryWelcome(false);
  store.setWorkingShelf(workingSections.load());
  const colourThemes = options.colourTheme ?? memoryColourTheme();
  // A published theme is painted later, once the environment offers it.
  const picked = COLOUR_THEME_CHOICES.find((choice) => choice.id === colourThemes.load().pick);
  if (picked && currentColourTheme() !== "none") setColourTheme(picked.id);

  let mode: TuiMode = "compose";
  let size = options.size;
  let sidebarCollapsed = false;
  // The detail panel's kind ("sourceControl", …) or null when closed, and
  // whether it has the keys (a focused source-control panel is "panel" mode).
  let rightPanel: string | null = null;
  let rightPanelFocused = false;
  let settingsOpen = false;
  let find: ThreadFind | undefined;
  // The file browser takes the conversation pane's place (FilesView).
  let filesOpen = false;
  // So do the Spaces and their pages (SpaceView).
  let spaceOpen = false;
  // Told what the user has seen, once the host is built.
  let visits: ReturnType<typeof createVisits> | null = null;
  // Requests an action started outside the composer (a worker's interrupt): `idle()` waits on them.
  const requests = new Set<Promise<unknown>>();
  // The prompt's editor rows (the composer's 3–8, or as set by Ctrl+Up / Ctrl+Down).
  let editorRows: number | undefined;
  let popoverRows = 0;
  let settlementSupported = false;
  let autoSettleOptOutSupported = false;
  let visitedTrackingSupported = false;
  let projectOrganizationSupported = false;
  let freshSessionsSupported = false;
  let environmentId: string | null = null;
  let environmentOs: string | null = null;
  let scrollTop = 0;
  // PgUp / PgDn on a pane that scrolls itself (settings, the diff): the brick
  // named by `pane` scrolls by `by` rows each time `seq` changes.
  let paneScroll = { pane: "", seq: 0, by: 0 };
  const scrollPane = (pane: string, by: number) => {
    paneScroll = { pane, seq: paneScroll.seq + 1, by };
    state.set("paneScroll", paneScroll);
    return true;
  };

  // keymap.json's entries; a rebind in the client changes this copy with the file.
  const keymapOverrides: Record<string, unknown> = { ...options.keymapOverrides };
  // What every text that names a key asks: the binding in effect right now.
  const keyName: KeyNameOf = keyNameOf(
    () => (state.get("keybindings") as { layers: Record<string, KeymapLayer> }).layers,
    keymapOverrides,
  );
  const state = createPropertyMap({
    mode,
    size,
    theme: tuiThemeState(),
    notifications: { items: [] },
    keybindings: {
      layers: reboundLayers(keymapOverrides),
      groups: liveGroups(reboundLayers(keymapOverrides), keymapOverrides),
      parity: KEYMAP_PARITY,
      retired: [] as string[],
    },
    projectActionKeys: {},
    paneScroll,
    plugins: { items: [], disabled: [], sources: {} } satisfies TuiPluginsState,
    pluginTabs: NO_PLUGIN_TABS,
    pluginExtras: NO_PLUGIN_EXTRAS,
    plannerHeader: null,
    heavyUse: null,
    reviewHeader: null,
    problems: { items: [] },
    connection: { state: "connecting" } satisfies TuiConnectionState,
    graphics: {
      inlineImages: options.inlineImages ?? null,
      protocol: options.imageProtocol ?? "kitty",
    } satisfies TuiGraphicsState,
    cluster: NO_CLUSTER_STATE,
    settingsSection: NO_SETTINGS_SECTION,
    updateNotice: null,
  });

  // The errors the status line showed, pinned until acknowledged (statusLog.ts).
  const statusLog = createStatusLog({
    state,
    now,
    clearCurrent: (errorText) => {
      const current = store.getState();
      if (current.statusKind !== "error" || current.status !== errorText) return;
      // The resting message: the shell's summary, or the store's own before it has one.
      if (current.shell)
        store.setStatus(shellSummary(current.shell, current.projectScopeIds), "info");
      else store.setStatus("Connecting…", "busy");
    },
    pick: (request) => composer!.pick(request),
    copy: (text) => options.copyToClipboard?.(text) === true,
    fail: (text) => store.setStatus(text, "error"),
    say: (text, kind) => store.setStatus(text, kind),
    sayable: (text) => sayable(store.getState().shell, text),
  });

  // "reconnecting" is a connection that was up and is lost: the environment is offline.
  let connectionPhase: TuiConnectionPhase = "connecting";
  const offline = () => connectionPhase === "reconnecting";

  const plugins = createPluginCatalog({
    state,
    status: (text, kind) => store.setStatus(text, kind),
    store: options.pluginStore,
    pluginDir: options.pluginDir,
    download: options.downloadPlugin,
    watch: options.watchPlugins,
  });
  // This machine and the rest of its cluster, read again whenever the MC says a machine came,
  // went or changed and whenever a connection comes up (`followMachines`).
  const machines = createMachineList(client);
  const machineFacts = createMachineFacts({
    client,
    machines,
    openStorage: () => dispatch("section.open", { id: "storage" }),
  });
  const worktreeStates = createWorktreeStates(client, () => publishSidebar(false));
  const machineReads = new Set<Promise<unknown>>();
  const followMachines = () => {
    const read = machines.read().catch(() => undefined);
    machineReads.add(read);
    void read.finally(() => machineReads.delete(read));
  };
  // The pages, marks and places the MCs' plugins add (`pluginTabs`); built once the shell is up.
  const pluginParts = createPluginParts({
    client,
    machines,
    state,
    openThread: (threadId) => dispatch("thread.open", { key: threadKey(threadId) }),
    selected: () => {
      if (pluginParts.selected() !== "") setMode("pluginPage");
      else if (mode === "pluginPage") setMode(restingMode());
      publishLayout();
    },
    // A plugin started, stopped or changed its kinds: marks and what is listed follow.
    marksChanged: () => publishSidebar(),
    openReview: (key, environmentId) =>
      dispatch("section.open", {
        id: "reviews",
        review: key,
        ...(environmentId === undefined ? {} : { environmentId }),
      }),
  });
  const refreshPlugins = () => {
    if (plugins.port()) plugins.publish();
  };
  let problems: ReadonlyArray<TuiProblem> = [];
  const addProblem = (problem: TuiProblem) => {
    log(`[qml ${problem.level}${problem.where ? ` ${problem.where}` : ""}] ${problem.message}`);
    problems = [...problems, problem].slice(-MAX_PROBLEMS);
    state.set("problems", { items: problems });
    // A plugin that failed may have left the registry.
    refreshPlugins();
    // Problems are listed in settings; one from before the first snapshot is
    // announced once the client is connected (the snapshot sets the status).
    if (store.getState().shell === null) startupProblems += 1;
    publishSettings();
  };
  let startupProblems = 0;

  const rowsNow = (next = store.getState()) =>
    buildRows(
      next.shell,
      next.expanded,
      next.settledShown,
      next.selection?.kind === "thread" ? listedAs(next.shell?.threads, next.selection.id) : null,
      next.filter,
      next.projectScopeIds,
      now(),
      next.showSettledPluginThreads,
      pluginParts.listed,
      next.workingShelf,
      next.projectFolders ? next.closedFolders : null,
      next.projectOrder,
      saidFor(next),
    );

  // Republish a key only when what it is derived from changed, so bindings
  // on other keys are not re-evaluated by every store emit.
  let last: StoreState | null = null;
  // Mermaid diagrams the MC drew, shared by replies, pages and the file viewer.
  const diagrams = createMermaidDiagrams(client);
  // Code coloured by its language, shared the same way.
  const codeColours = createCodeColours();
  const timestampFormats = options.timestampFormat ?? memoryTimestampFormat();
  let timestampFormat = timestampFormats.load();
  const effortDisplays = options.effortDisplay ?? memoryEffortDisplay();
  let effortDisplay = effortDisplays.load();
  // Work is timed by the MC, so its running time counts with the MC's clock.
  const mcClock = createMcClock({
    client,
    nowMs: () => Date.parse(now()),
    changed: () => {
      threadView.dispatch("timeline.tick", null);
      agents.dispatch("agents.tick", null);
      publishSidebar(false);
    },
  });
  const threadView = createThreadView({
    keyName,
    store,
    client,
    state,
    diagrams,
    codeColours,
    mode: () => mode,
    setMode: (next) => setMode(next),
    nowMs: () => Date.parse(now()),
    after: (ms, run) => after(ms, run),
    mcNowMs: mcClock.nowMs,
    timestampFormat: () => timestampFormat,
    environmentId: () => environmentId,
    otherAlerts: machineFacts.alerts,
    inlineImages: (options.inlineImages ?? null) !== null,
    ...(options.cellPixels ? { cellPixels: options.cellPixels } : {}),
    // The image preview fills the conversation pane (ImageLightbox).
    size: () => ({ columns: layout.chatWidth, rows: layout.panesRows }),
    offline: () => offline(),
    terminalRows: () => size.rows,
    drawnAsks: () => options.drawnAsks?.() ?? null,
    // A detail panel too wide to share takes the conversation's place (ShellWindow).
    conversationShown: () => findableThread() !== null && !layout.rightPanel.asMain,
    promptText: () => (state.get("composer") as { text?: string } | undefined)?.text ?? "",
    clearPromptText: () => void composer?.dispatch("composer.text.set", { text: "" }),
    composerWidth: () => composerSurfaceWidth(layout.chatWidth),
    paneReplacedChanged: () => publishLayout(),
    openFile: (path) => void files.dispatch("files.view", { path, alone: true }),
    onQuestionChange: () => composer?.sync(),
    onAnswerTyped: (before, answer) => composer?.answerTyped(before, answer),
    offersSkill: (name) => composer?.offersSkill(name) ?? false,
    agentName: (instanceId) => composer?.agentName(instanceId),
    modelLabel: (reference) => composer?.modelLabel(reference) ?? null,
    commitDiffs: () => {
      const { detail, shell } = store.getState();
      return showsCommits(machineFacts, shell, detail?.projectId ?? null);
    },
    cannotResume: (instanceId) => composer?.cannotResume(instanceId) ?? false,
    handsOff: (detail) => composer?.handsOff(detail) ?? false,
    rewind: () => composer?.rewind,
    giveBack: (threadId, text, records, files) =>
      composer?.giveBack(threadId, text, records, files),
    uploads: () => composer?.uploads,
    outgoing: (threadId) => composer?.outgoing(threadId) ?? [],
    ownChangesSettled: (threadId) => composer?.ownChangesSettled(threadId) ?? Promise.resolve(),
    copyToClipboard: options.copyToClipboard,
    copyImages: copiedImages.copyImages,
    mutedThreads: options.mutedThreads,
    answers: options.kept?.answers,
  });
  let layout: TuiLayoutState;
  state.set("sideChat", null);
  const sideChats = createSideChats({
    client,
    store,
    state,
    facts: machineFacts,
    keyName,
    nowMs: mcClock.nowMs,
    offline: () => offline(),
    paneWidth: () => paneBeside()?.width ?? null,
    layoutChanged: () => publishLayout(),
    openThread: (threadId, unlisted) =>
      // Not in the list yet only when it was just made here.
      void dispatch("thread.open", { key: threadKey(threadId), unlisted, made: unlisted }),
    status: (text, kind) => store.setStatus(text, kind),
    attempt: statusLog.attempt,
    menu: (spec) => composer!.pick(spec),
    track: (request) => track(request),
  });
  // The rows each popover above the prompt asks for, as ChatView sums them.
  const wantedPopoverRows = () =>
    (addProject.isOpen() ? Math.floor(size.rows * 0.55) : 0) +
    (composer?.pickerRows() ?? 0) +
    (palette.isOpen() ? Math.floor(size.rows * 0.5) : 0) +
    (mode === "revert"
      ? Math.min(
          Math.max(
            revertableCheckpoints(store.getState().detail?.checkpoints ?? []).length,
            (store.getState().detail?.messages ?? []).filter((message) => message.role === "user")
              .length,
          ),
          8,
        ) + 3
      : 0) +
    (mode === "confirmDelete" ? 4 : 0);
  /** The other of a thread and its side chat is beside the one with the prompt. */
  const paneBeside = () => (layout?.rightPanel.kind === SIDE_CHAT_PANE ? layout.rightPanel : null);
  const publishLayout = () => {
    const previous = layout;
    const beside = composer?.draft() ? null : sideChats.current();
    const popoverOpen = wantedPopoverRows() > 0 || mode === "contextMenu";
    // ChatView's rename, commit and filter focus: the prompt is one line.
    const oneLineComposer =
      mode === "rename" ||
      mode === "commit" ||
      mode === "filter" ||
      mode === "join" ||
      mode === "ask";
    layout = buildTuiLayoutState({
      size,
      sidebarCollapsed,
      // Like ChatView, the panel hides (without closing) while settings, the
      // files, diff or image view has the conversation pane.
      rightPanel:
        filesOpen || spaceOpen || settingsOpen || sections?.isOpen() || threadView.paneReplaced()
          ? null
          : (rightPanel ?? (beside ? SIDE_CHAT_PANE : null)),
      rightPanelFocused,
      rightPanelBefore: beside?.before === true,
      mode,
      // The drawer slot follows the selected thread's terminal.
      drawerOpen: terminal.visible(),
      drawerRows: terminal.preferredRows(),
      editorRows: oneLineComposer ? 1 : editorRows,
      popoverRows: popoverRows + wantedPopoverRows(),
      oneLineEditor: popoverOpen || oneLineComposer,
      composerChromeRows: composer?.chromeRows({ oneLine: oneLineComposer, popover: popoverOpen }),
    });
    state.set("layout", layout);
    // The list's rows are drawn to its width and windowed to its height.
    if (JSON.stringify(sidebarSize()) !== sidebarSized) publishSidebar();
    threadView.setPaneWidth(layout.chatWidth);
    if (previous?.chatWidth !== layout.chatWidth || previous?.panesRows !== layout.panesRows) {
      threadView.resize();
      files?.sync();
      space?.sync();
      sections?.relayout();
    }
    sourceControl.resize();
    agents.resize();
    sideChats.publish();
    // The footer's compact form follows the conversation width.
    composer?.relayout();
    // The palette and the add-project list window to the rows they were given.
    if (previous?.chatWidth !== layout.chatWidth || previous?.popoverRows !== layout.popoverRows) {
      palette.sync();
      addProject.relayout();
    }
    if (settingsOpen && previous?.chatWidth !== layout.chatWidth) publishSettings();
    // What took the conversation's place may be gone: the thread is being read again.
    visits?.sync();
  };
  /** The popover's inner width and content rows (ChatView's mainWidth - 4 and pickerContentRows). */
  const popoverViewport = () => {
    // Before the first layout (while the host is built) nothing is open.
    const current = layout as TuiLayoutState | undefined;
    return {
      width: Math.max(1, (current?.chatWidth ?? size.columns) - 4),
      maxRows: Math.max(2, (current?.popoverRows ?? 0) - 3),
    };
  };
  const publishSettings = () => {
    const current = store.getState();
    state.set(
      "settings",
      buildTuiSettingsState({
        active: settingsOpen,
        detail: current.detail,
        vcsStatus: current.vcsStatus,
        cluster: cluster.state(),
        keyName,
        keyGroups: (state.get("keybindings") as { groups: ReadonlyArray<KeyBindingGroup> }).groups,
        extra: [
          ...(options.environments
            ? [
                {
                  title: "Environments",
                  rows: [["press e", "switch to another environment, or pair with one"] as const],
                },
              ]
            : []),
          ...features.settingsGroups(),
          ...(problems.length > 0
            ? [
                {
                  title: "Problems",
                  rows: problems.map((problem) => [problem.level, problem.message] as const),
                },
              ]
            : []),
        ],
        loadBalancing: loadBalancing.state(),
        // Before the first layout the pane is the whole terminal.
        width: (layout as TuiLayoutState | undefined)?.chatWidth ?? size.columns,
      }),
    );
  };
  // The thread list's width and height: the list pane, or the whole terminal
  // when it opens over the conversation.
  const sidebarSize = () => ({
    width: layout?.sidebarAsMain ? size.columns : (layout?.listWidth ?? 0),
    rows: size.rows,
  });
  let sidebarSized = "";
  // The rows below the list (plugin sections, the footer), as the Sidebar reports them.
  let sidebarReserved = 0;
  /** `follow`: scroll the selection back into view (not after the mouse wheel). */
  const publishSidebar = (follow = true) => {
    const next = store.getState();
    const box = sidebarSize();
    sidebarSized = JSON.stringify(box);
    // A side chat has no row of its own: its thread's is the one that is open.
    const selectedThreadId =
      next.selection?.kind === "thread" ? listedAs(next.shell?.threads, next.selection.id) : null;
    const at = now();
    const sidebar = buildTuiSidebarState({
      shell: next.shell,
      rows: rowsNow(next),
      selectedThreadId,
      selection:
        selectedThreadId === null ? next.selection : { kind: "thread", id: selectedThreadId },
      focusedFolder: next.focusedFolder,
      projectScopeIds: next.projectScopeIds,
      filter: next.filter,
      now: at,
      workNowMs: mcClock.homeNowMs(),
      settlementSupported,
      draft: sidebarDraft(),
      waitingDrafts: composer?.waitingDrafts() ?? [],
      viewportRows: Math.max(1, resolveSidebarListViewport(box.rows) - sidebarReserved),
      scrollTop,
      followSelection: follow,
      markOf: pluginParts.markOf,
      worktreeState: worktreeStates.stateOf,
      ...(box.width > 0 ? { width: box.width } : {}),
    });
    scrollTop = sidebar.scrollTop;
    state.set("sidebar", sidebar);
    const due = nextSidebarRefreshAt(next.shell, Date.parse(at));
    // A row that counts seconds is due each second, but only while it is on screen.
    const onScreen = box.width > 0 ? sidebar.visibleRows : [];
    const rowsDue = onScreen.flatMap((row) =>
      row.kind === "thread" && row.thread.changesInMs !== undefined ? [row.thread.changesInMs] : [],
    );
    state.set("clock", {
      refreshInMs:
        due === null ? 0 : Math.max(1, Math.ceil(Math.min(due - Date.parse(at), ...rowsDue))),
    } satisfies TuiClockState);
    // Last: one that is known already publishes the list again at once.
    worktreeStates.follow(
      onScreen.flatMap((row) =>
        row.kind === "thread" && isCard(row.thread) && row.thread.worktree
          ? [row.thread.worktree]
          : [],
      ),
    );
  };
  const publishPage = () => {
    const next = store.getState();
    const draft = composer?.draft() ?? null;
    state.set(
      "page",
      draft
        ? {
            kind: "draft",
            draftId: draft.draftId,
            projectKey: draft.projectId === null ? null : projectKey(draft.projectId),
            projectTitle:
              next.shell?.projects.find((project) => project.id === draft.projectId)?.title ?? null,
          }
        : pageFor(next, next.selection?.kind === "thread" ? next.selection.id : null),
    );
  };
  const publishStatus = () => {
    const { shell, status, statusKind: kind } = store.getState();
    state.set("status", { kind, text: sayable(shell, status) } satisfies TuiStatusState);
  };
  const publish = () => {
    const next = store.getState();
    const prev = last;
    last = next;
    if (
      !prev ||
      prev.shell !== next.shell ||
      prev.expanded !== next.expanded ||
      prev.settledShown !== next.settledShown ||
      prev.showSettledPluginThreads !== next.showSettledPluginThreads ||
      prev.selection !== next.selection ||
      prev.filter !== next.filter ||
      prev.messageMatches !== next.messageMatches ||
      prev.projectScopeIds !== next.projectScopeIds ||
      prev.workingShelf !== next.workingShelf ||
      prev.projectFolders !== next.projectFolders ||
      prev.projectOrder !== next.projectOrder ||
      prev.closedFolders !== next.closedFolders ||
      prev.focusedFolder !== next.focusedFolder
    ) {
      publishSidebar();
    }
    if (prev?.shell == null && next.shell !== null && startupProblems > 0) {
      const count = startupProblems;
      startupProblems = 0;
      queueMicrotask(() =>
        store.setStatus(
          `${count} problem${count === 1 ? "" : "s"} at startup: see Settings${
            keyName("palette.open") === null ? "" : ` (${keyName("palette.open")})`
          }`,
          "error",
        ),
      );
    }
    if (prev?.shell == null && next.shell !== null && welcomes.isFresh()) queueMicrotask(greet);
    if (!prev || prev.status !== next.status || prev.statusKind !== next.statusKind) {
      statusLog.note({ kind: next.statusKind, text: next.status });
      publishStatus();
    }
    if (
      !prev ||
      prev.selection !== next.selection ||
      prev.detail !== next.detail ||
      prev.shell !== next.shell
    ) {
      publishPage();
      // A header goes with the conversation: not before the thread's detail has loaded, when the
      // pane still shows the "Select a thread" hint.
      const open =
        next.selection?.kind === "thread" && next.detail?.id === next.selection.id
          ? next.shell?.threads.find((thread) => thread.id === next.selection!.id)
          : undefined;
      pluginParts.showThread(
        open?.plugin ? { id: open.id, title: open.title, plugin: open.plugin } : null,
      );
    }
    threadView.sync(next, prev);
    if (find?.threadId() != null) {
      if (next.selection?.kind !== "thread" || next.selection.id !== find.threadId()) closeFind();
      else if (prev?.detail !== next.detail) find.threadChanged();
    }
    sourceControl.publish(prev, next);
    agents.publish(prev, next);
    if (!prev || prev.shell !== next.shell || prev.selection !== next.selection) sideChats.sync();
    if (!prev || prev.shell !== next.shell || prev.selection !== next.selection)
      heavyRuns.publish();
    if (!prev || prev.detail !== next.detail || prev.vcsStatus !== next.vcsStatus) {
      publishSettings();
    }
    if (!prev || prev.selection !== next.selection || prev.detail !== next.detail) {
      terminal.sync();
      clientActivity.sync();
    }
    if (prev && prev.selection !== next.selection) {
      files.close();
      space.close();
    }
    if (prev && prev.shell !== next.shell) addProject.sync();
    visits?.sync();
  };

  /**
   * The first look at a new installation's workspace: an empty one gets the Welcome page, and
   * one with work in it has no need of it, now or later.
   */
  const greet = () => {
    const { shell } = store.getState();
    if (shell === null) return;
    const settled = shell.settledLeftOut ?? [];
    if (shell.projects.length + shell.threads.length + settled.length > 0) {
      return welcomes.markDone();
    }
    // Whoever is on the way somewhere already gets there; the page comes next time.
    const busy = settingsOpen || filesOpen || spaceOpen || composer?.draft() != null;
    if (busy || (mode !== "compose" && mode !== "list")) return;
    dispatch("section.open", { id: "welcome", first: true });
  };

  /**
   * "compose" means the prompt has the keys: the new-thread draft's when one
   * is open, else an open question when one waits.
   */
  const setMode = (requested: TuiMode) => {
    // An open settings page keeps the keys when a menu over it closes.
    const next =
      requested === "compose"
        ? (sections?.mode() ??
          // The file browser keeps the keys when the palette over it closes.
          (filesOpen
            ? files.mode()
            : spaceOpen
              ? space.mode()
              : pluginParts.selected() !== ""
                ? "pluginPage"
                : composer?.draft()
                  ? "newThread"
                  : find?.threadId() != null
                    ? "find"
                    : threadView.composeMode()))
        : requested;
    if (next === mode) return;
    if (mode === "list") store.leaveList();
    mode = next;
    state.set("mode", mode);
    publishLayout();
    // The page that took the diff's pane is closed.
    if (requested === "compose" && next === threadView.composeMode() && !settingsOpen) {
      threadView.resumeDiff();
    }
  };
  // Where keys go when a menu, prompt or palette closes (setMode resolves it).
  const restingMode = (): TuiMode =>
    // An open diff has them, unless something shows over it.
    threadView.diffOpen() &&
    !filesOpen &&
    !spaceOpen &&
    !settingsOpen &&
    !sections?.isOpen() &&
    pluginParts.selected() === "" &&
    !composer?.draft()
      ? "diff"
      : "compose";
  /**
   * The draft's sidebar row: only a draft with a project and content is listed, until the
   * thread it becomes is.
   */
  const sidebarDraft = () => {
    const draft = composer?.draft();
    if (!draft?.projectId) return null;
    const made =
      draft.threadId !== null &&
      wholeShell(store.getState().shell)?.threads.some(({ id }) => id === draft.threadId) === true;
    const listed = draft.hasContent && !made;
    return { draftId: draft.draftId, projectId: draft.projectId, listed };
  };

  /** The thread whose conversation is on screen, the one find works on. */
  const findableThread = (): string | null => {
    const { selection, detail } = store.getState();
    const covered =
      filesOpen ||
      spaceOpen ||
      settingsOpen ||
      sections?.isOpen() ||
      threadView.paneReplaced() ||
      pluginParts.selected() !== "" ||
      composer?.draft();
    return !covered && selection?.kind === "thread" && detail?.id === selection.id
      ? selection.id
      : null;
  };
  const closeFind = () => {
    find?.close();
    if (mode === "find") setMode(restingMode());
  };

  /** The mode a focused detail panel of `kind` takes. */
  const panelMode = (kind: string | null): TuiMode | null =>
    kind === SOURCE_CONTROL_PANEL
      ? sourceControl.focusMode()
      : kind === AGENTS_PANEL
        ? "agents"
        : null;

  /** Open `kind` in the detail panel (null closes it); a focused panel takes the keys. */
  const setRightPanel = (kind: string | null, focused: boolean) => {
    // The file browser hides the panel; asking for the agents panel's keys closes it,
    // so the keys never go to a panel the user cannot see. An edit not saved yet keeps
    // it open: closing would drop the text if the save it starts failed too.
    if (kind === AGENTS_PANEL && focused && filesOpen) {
      const unsaved = files.unsaved();
      if (unsaved !== null) {
        store.setStatus(
          files.mode() === "fileEdit"
            ? `Save ${unsaved} before opening the agents panel.`
            : `${unsaved} was not saved: copy the edit or close the file before opening the agents panel.`,
          "error",
        );
        return;
      }
      files.close();
    }
    const previous = rightPanel;
    rightPanel = kind;
    rightPanelFocused = kind !== null && focused;
    const wasSourceControl = previous === SOURCE_CONTROL_PANEL;
    const isSourceControl = rightPanel === SOURCE_CONTROL_PANEL;
    if (isSourceControl !== wasSourceControl) sourceControl.panelChanged(isSourceControl);
    if ((previous === AGENTS_PANEL) !== (rightPanel === AGENTS_PANEL)) {
      agents.panelChanged(rightPanel === AGENTS_PANEL);
    }
    publishLayout();
    const focusMode = rightPanelFocused ? panelMode(rightPanel) : null;
    if (focusMode) setMode(focusMode);
    else if (mode === "panel" || mode === "commit" || mode === "agents") setMode(restingMode());
  };
  /** The plugin that serves a project's pull requests, when the project's machine has it off. */
  const hostPluginOffFor = (projectId: string | null) => {
    const { shell, selection, detail, vcsStatus } = store.getState();
    const project = shell?.projects.find(({ id }) => id === projectId);
    const open = selection?.kind === "thread" && detail?.projectId === projectId;
    return hostPluginOff(machineFacts, project, open ? vcsStatus : null);
  };
  const openHostPluginOff = () => {
    const { shell, selection, detail } = store.getState();
    if (selection?.kind !== "thread") return null;
    const thread = shell?.threads.find(({ id }) => id === selection.id);
    return hostPluginOffFor(
      (detail?.id === selection.id ? detail.projectId : thread?.projectId) ?? null,
    );
  };
  const sourceControl = createSourceControl({
    pullRequestsOff: () => openHostPluginOff() !== null,
    store,
    state,
    setMode: (next) => setMode(next),
    panel: () => ({
      open: rightPanel === SOURCE_CONTROL_PANEL,
      focused: rightPanel === SOURCE_CONTROL_PANEL && rightPanelFocused,
    }),
    width: () => (layout ? layout.rightPanel.width : 0),
    focusPanel: () => setRightPanel(SOURCE_CONTROL_PANEL, true),
    mode: () => mode,
    menu: (spec) => composer!.pick(spec),
    closeMenu: (title) => composer?.closeMenu(title),
    composerWidth: () => (layout ? layout.chatWidth - 4 : 76),
    commitKey: (action) => {
      const layers = (state.get("keybindings") as { layers: Record<string, KeymapLayer> }).layers;
      const chord = effectiveChord(layers, keymapOverrides, "commit", action);
      return chord === null ? null : chordHint(chord);
    },
    copyToClipboard: options.copyToClipboard,
  });
  const mayOperate = async () => {
    const scopes = await client.getSessionScopes?.();
    return !scopes || effectiveScopes(scopes).has("orchestration:operate");
  };
  const track = (request: Promise<unknown>) => {
    const done = () => void requests.delete(request);
    requests.add(request);
    request.then(done, done);
  };
  const agents = createAgentsPanel({
    store,
    state,
    panel: () => ({
      open: rightPanel === AGENTS_PANEL && (layout?.rightPanel.visible ?? false),
      focused: rightPanel === AGENTS_PANEL && rightPanelFocused,
    }),
    size: () => ({
      width: layout ? layout.rightPanel.width : 0,
      height: layout ? layout.panesRows : 0,
    }),
    nowMs: mcClock.nowMs,
    menu: (spec) => composer!.pick(spec),
    openThread: (threadId, open) => {
      const focused = rightPanelFocused && open?.keepFocus === true;
      dispatch("thread.open", { key: threadKey(threadId) });
      // A panel standing in for the conversation closes, so the opened thread is
      // what the user sees; ^X a brings it back, with its way to the parent.
      if (layout?.rightPanel.asMain) setRightPanel(null, false);
      else setRightPanel(AGENTS_PANEL, focused);
    },
    interrupt: (threadId, runId) => client.interrupt(ThreadId.make(threadId), runId),
    interruptibleRun: (threadId) => client.interruptibleRun(ThreadId.make(threadId)),
    stopWithoutRun: (threadId) => client.stopWithoutRun(ThreadId.make(threadId)),
    stopSubagent: (threadId, ...rest) => client.stopSubagent(ThreadId.make(threadId), ...rest),
    accountName: (instanceId) => composer?.accountName(instanceId) ?? null,
    mayOperate,
    track,
  });
  const heavyRuns = createHeavyRuns({
    client,
    store,
    state,
    menu: (spec) => composer!.pick(spec),
    offline: () => offline(),
    mayOperate,
    track,
    keyName,
  });

  /** The selected thread's terminal and file workspace: its worktree, else the project root. */
  const selectedWorkspace = (): (TerminalThread & { readonly projectId: string | null }) | null => {
    const current = store.getState();
    if (current.selection?.kind !== "thread") return null;
    const threadId = current.selection.id;
    const shellThread = current.shell?.threads.find((thread) => thread.id === threadId);
    const detail = current.detail?.id === threadId ? current.detail : null;
    const projectId = detail?.projectId ?? shellThread?.projectId;
    const worktreePath = detail?.worktreePath ?? shellThread?.worktreePath ?? null;
    const workspaceRoot =
      current.shell?.projects.find((project) => project.id === projectId)?.workspaceRoot ??
      process.cwd();
    return {
      threadId,
      title: detail?.title ?? shellThread?.title ?? "",
      cwd: worktreePath ?? workspaceRoot,
      worktreePath,
      projectId: projectId ?? null,
      env: (worktreePath) =>
        projectScriptRuntimeEnv({ project: { cwd: workspaceRoot }, worktreePath }),
    };
  };
  /** The machine a project is on; undefined without a cluster, or for one no longer listed. */
  const machineOf = (projectId: string | null) =>
    store.getState().shell?.projects.find((project) => project.id === projectId)?.machineId;
  // The MC does background work (git fetches) only for what a client is looking at.
  const clientActivity = createClientActivity({
    client,
    watching: () => {
      const workspace = selectedWorkspace();
      return workspace ? { threadId: workspace.threadId, cwd: workspace.cwd } : null;
    },
    now,
    after: (ms, run) => after(ms, run),
  });
  const after =
    options.after ??
    ((ms: number, run: () => void) => {
      const timer = setTimeout(run, ms);
      return () => clearTimeout(timer);
    });
  state.set("threadFind", null);
  find = createThreadFind({
    search: (input) => client.searchThread(input),
    after,
    show: (match, stay) => threadView.showFound(match, stay),
    publish: (next) =>
      state.set(
        "threadFind",
        next && {
          ...next,
          hint: [
            "Find in thread",
            ...keyed(keyName("thread.find.next", "find"), "next"),
            ...keyed(keyName("thread.find.previous", "find"), "previous"),
            ...keyed(keyName("thread.find.close", "find"), "close"),
          ].join(" · "),
        },
      ),
  });
  visits = createVisits({
    client,
    open: () => {
      const { selection, detail, shell } = store.getState();
      // Something else in the conversation's place, or a list over it, shows no thread.
      const hidden =
        settingsOpen ||
        filesOpen ||
        spaceOpen ||
        sections?.isOpen() === true ||
        layout.sidebarAsMain ||
        composer?.draft() != null;
      if (hidden || selection?.kind !== "thread" || detail?.id !== selection.id) return null;
      return shell?.threads.find((thread) => thread.id === selection.id) ?? null;
    },
    ready: () => visitedTrackingSupported && !offline(),
    now,
    after,
  });
  // A sign-in or an install runs in the drawer in the selected thread's place.
  const setup: AgentSetup = createAgentSetup({ client, terminal: () => terminal });
  // The terminal fills the `layout.drawer` slot; the layout sizes it.
  const terminal = createTerminalController({
    keyName,
    client,
    store,
    thread: () => setup.thread() ?? selectedWorkspace(),
    width: () => layout.mainWidth,
    rows: () => layout.drawer.rows,
    layoutChanged: () => {
      publishLayout();
      setup.drawerChanged();
    },
    isFocused: () => mode === "terminal",
    setFocused: (focused) => {
      if (focused) setMode("terminal");
      else if (mode === "terminal") setMode(restingMode());
    },
    copyToClipboard: options.copyToClipboard ?? (() => false),
    colours: () => terminalColours(THEME, options.outerColours?.() ?? null),
    publish: (next) => state.set("terminal", next),
  });
  /** The MC that has `project` keeps its pin and archive: without that, neither is offered. */
  const keepsOrganization = (project: TuiProjectShell) => {
    const [home, ...others] = store.getState().shell?.machines ?? [];
    return project.machineId === undefined || project.machineId === home?.id
      ? projectOrganizationSupported
      : others.find(({ id }) => id === project.machineId)?.projectOrganization === true;
  };
  /** The MC that has the thread can start a fresh session in it: without that, no "/clear". */
  const startsFresh = (threadId: string) => {
    const { shell } = store.getState();
    const [home, ...others] = shell?.machines ?? [];
    const machine = shell?.threads.find(({ id }) => id === threadId)?.machine;
    return machine === undefined || machine === home?.label
      ? freshSessionsSupported
      : others.find(({ label }) => label === machine)?.freshSessions === true;
  };
  const pinning: ProjectPinning = (projectId) => {
    const all = store.getState().shell?.projects ?? [];
    const project = all.find(({ id }) => id === projectId);
    const pin =
      project &&
      organizeActions(checkoutsOf(all, project), keepsOrganization).find(({ id }) => id === "pin");
    if (!pin) return null;
    return { label: pin.label, run: () => void dispatch("project.pin", { projectId }) };
  };
  /** This MC's own projects. */
  const homeProjects = () => {
    const shell = store.getState().shell;
    const home = shell?.machines?.[0]?.id;
    return (shell?.projects ?? []).filter(
      (project) => project.machineId === undefined || project.machineId === home,
    );
  };
  // The project whose folder the file browser shows, and the one it opens on next instead
  // of the thread's (a Space page's file).
  let filesProject: string | null = null;
  let filesFor: { readonly projectId: string; readonly cwd: string } | null = null;
  // That project, for as long as the browser is open on it.
  let filesPinned: string | null = null;
  // The file browser and viewer take the conversation pane's place.
  const files = createFilesController({
    client: filesOnMachine(client, () => filesFor?.projectId ?? filesPinned),
    diagrams,
    codeColours,
    cwd: () => filesFor?.cwd ?? selectedWorkspace()?.cwd ?? null,
    machine: () => {
      const machines = store.getState().shell?.machines ?? [];
      const id = machineOf(filesProject) ?? machines[0]?.id;
      return machines.find((machine) => machine.id === id)?.label || null;
    },
    project: () =>
      store.getState().shell?.projects.find((project) => project.id === filesProject)?.title ??
      null,
    drawsImages: (options.inlineImages ?? null) !== null,
    ...(options.cellPixels ? { cellPixels: options.cellPixels } : {}),
    ...(options.decodeImage ? { decodeImage: options.decodeImage } : {}),
    ...(options.preferredEditor ? { preferredEditor: options.preferredEditor } : {}),
    menu: (spec) => composer!.pick(spec),
    height: () => layout.panesRows,
    width: () => layout.chatWidth,
    setOpen: (open) => {
      filesOpen = open;
      filesPinned = (open && filesFor?.projectId) || null;
      if (open) {
        space.close();
        filesProject = filesFor?.projectId ?? selectedWorkspace()?.projectId ?? null;
        if (filesProject !== null) space.refreshSpaceFiles(filesProject);
      }
      publishLayout();
      if (open) setMode("files");
      // A file opened from a diff goes back to it.
      else if (mode === "files" || mode === "fileEdit") setMode(restingMode());
    },
    status: (text, kind) => store.setStatus(text, kind),
    setEditing: (editing) => {
      if (editing) setMode("fileEdit");
      else if (mode === "fileEdit") setMode("files");
    },
    publish: (next) => state.set("files", next),
    copy: (text) => options.copyToClipboard?.(text) === true,
    attach: (path) => composer!.dispatch("composer.attach", { path }),
    canAttach: () => {
      const context = composer!.context();
      return (
        (context.newDraft || store.getState().selection?.kind === "thread") &&
        context.attachmentCount < PROVIDER_SEND_TURN_MAX_ATTACHMENTS
      );
    },
  });
  // The Spaces and their pages take the conversation pane's place too.
  const home = options.homeDir ?? NodeOS.homedir();
  const space = createSpaceController({
    keyName,
    client,
    diagrams,
    codeColours,
    height: () => layout.panesRows,
    width: () => layout.chatWidth,
    setOpen: (open) => {
      spaceOpen = open;
      if (open) {
        // One pane at a time: the files, the settings and a settings page give way.
        files.close();
        sections!.close();
        if (settingsOpen) dispatch("settings.close");
        dispatch("diff.leave");
      }
      publishLayout();
      if (open) setMode("space");
      else if (mode === "space" || mode === "pagePrompt") setMode(restingMode());
      palette.sync();
    },
    publish: (next) => state.set("space", next),
    status: (text, kind) => store.setStatus(text, kind),
    ask: (spec) => ask.ask(spec),
    menu: (spec) => composer!.pick(spec),
    copy: (text) => options.copyToClipboard?.(text) === true,
    drawsImages: (options.inlineImages ?? null) !== null,
    cellPixels: () => options.cellPixels?.() ?? null,
    get origin() {
      return options.origin;
    },
    readLocalText:
      options.readLocalText ??
      ((path) => NodeFSP.readFile(path.replace(/^~(?=$|\/)/, home), "utf8")),
    readLocalBytes:
      options.readLocalBytes ??
      (async (path, maxBytes) => {
        const file = path.replace(/^~(?=$|\/)/, home);
        const { size } = await NodeFSP.stat(file);
        if (size > maxBytes) {
          throw new Error(`an image may be at most ${maxBytes / (1024 * 1024)} MB`);
        }
        return NodeFSP.readFile(file);
      }),
    threads: () =>
      (store.getState().shell?.threads ?? []).map((thread) => ({
        id: thread.id,
        title: thread.title,
        wait: threadWait(thread),
      })),
    mayShowThread: (threadId) => mayShow(store.getState().shell, threadId),
    moreThreads: () => (store.getState().shell?.settledLeftOut?.length ?? 0) > 0,
    currentThreadId: () => {
      const selection = store.getState().selection;
      return selection?.kind === "thread" ? selection.id : null;
    },
    openThread: (threadId) => {
      space.close();
      dispatch("thread.open", { key: threadKey(threadId) });
    },
    projects: () => {
      const { pickable, archived } = organizeProjects(store.getState().shell?.projects ?? []);
      return [
        ...pickable.map(({ id, title }) => ({ id, title, archived: false })),
        ...archived.map(({ id, title }) => ({ id, title, archived: true })),
      ];
    },
    ...(options.projectSections ? { projectSections: options.projectSections } : {}),
    machineId: () => environmentId,
    nowMs: () => Date.parse(now()),
    ...(options.spaceDrafts ? { drafts: options.spaceDrafts } : {}),
    showFile: (projectId, path) => {
      const project = store.getState().shell?.projects.find((entry) => entry.id === projectId);
      if (!project) {
        store.setStatus("The page's project is on no machine this client reaches now.", "error");
        return;
      }
      space.close();
      filesFor = { projectId, cwd: project.workspaceRoot };
      dispatch("files.view", { path });
      filesFor = null;
    },
    commandsChanged: () => palette.sync(),
    // The prompt below the page writes on it: it re-aims, and ^P moves the keys.
    promptChanged: () => {
      if (mode === "space" || mode === "pagePrompt") setMode("compose");
      composer?.relayout();
    },
    askInPrompt: () => composer?.dispatch("composer.page.ask"),
  });
  // Adding a project is a page over the conversation (mode "project").
  const addProject = createAddProjectController({
    client,
    store,
    // The other machines are reached through the MC this client is paired with.
    machines: () => {
      if (offline()) return [];
      const listed = store.getState().shell?.machines ?? [];
      return listed.length === 0
        ? [{ id: null, label: "" }]
        : listed.filter((machine) => machine.online);
    },
    openConnections: () => dispatch("settings.environments"),
    currentProject: () => {
      const current = store.getState();
      const selection = current.selection;
      const projectId =
        selection?.kind === "project"
          ? selection.id
          : selection?.kind === "thread"
            ? current.shell?.threads.find((thread) => thread.id === selection.id)?.projectId
            : soleProjectScope(current);
      return current.shell?.projects.find((project) => project.id === projectId) ?? null;
    },
    foldsCase: () => environmentOs === "windows" || environmentOs === "darwin",
    viewport: () => {
      const { width, maxRows } = popoverViewport();
      return { width, maxRows: Math.max(4, maxRows) };
    },
    setOpen: (open) => setMode(open ? "project" : restingMode()),
    // The new project opens on a new-thread draft (pre-filled when created from a template).
    openDraft: (projectId, initialPrompt) => {
      if (initialPrompt && initialPrompt.length > 0 && composer?.draft()?.hasContent) {
        dispatch("newThread.cancel");
      }
      dispatch("thread.new", { projectKey: projectKey(projectId) });
      if (initialPrompt && initialPrompt.length > 0) {
        dispatch("composer.text.set", { text: initialPrompt });
      }
    },
    publish: (next) => state.set("addProject", next),
  });
  // The cluster: status in settings, invite / join / remove / switch off from the palette.
  const cluster = createClusterController({
    client,
    store,
    setMode: (next) => setMode(next),
    restingMode,
    copyToClipboard: options.copyToClipboard,
    removed: space.machineRemoved,
    holds: (id) => {
      const draft = composer!.draft();
      if (draft?.hasContent && machineOf(draft.projectId) === id)
        return "Send or close the new thread you are writing there first.";
      const unsaved = files.unsaved();
      return unsaved !== null && machineOf(filesProject) === id ? `Save ${unsaved} first.` : null;
    },
    // The MC tells of a machine that comes or goes, not of one that was already away.
    switched: followMachines,
    publish: (next) => {
      state.set("cluster", next);
      if (settingsOpen) publishSettings();
      sections?.clusterChanged();
      palette.sync();
    },
  });
  // The settings pages (scheduled tasks, diagnostics, …) take the conversation's place.
  let sections: SettingsSections | null = null;
  sections = createSettingsSections({
    keyName,
    client,
    machines,
    store,
    mode: () => mode,
    setMode: (next) => setMode(next),
    restingMode,
    pane: () => ({ width: layout.chatWidth, rows: layout.panesRows }),
    copyToClipboard: options.copyToClipboard,
    openThread: (threadId, projectId) => {
      if (projectId !== undefined) store.followProject(projectId);
      dispatch("thread.open", { key: threadKey(threadId) });
    },
    get origin() {
      return options.origin;
    },
    now: () => Date.parse(now()),
    publish: (next) => state.set("settingsSection", next),
    openChanged: () => publishLayout(),
  });
  // A server behind this app is offered its update over the conversation.
  const updateNotice = createUpdateNotice({
    keyName,
    client,
    appVersion: options.appVersion ?? null,
    dismissed: options.dismissedUpdates ?? memoryMutedThreads(),
    publish: (notice) => {
      state.set("updateNotice", notice);
      palette.sync();
    },
  });
  /** Why the client cannot leave this environment now: what is not saved or sent would be lost. */
  const cannotLeave = (): string | null => {
    const unsaved = files.unsaved();
    if (unsaved !== null) return `Save ${unsaved} before leaving this environment.`;
    if ((state.get("git") as TuiGitState).commitPrompt !== null) {
      return "Finish or cancel the commit before leaving this environment.";
    }
    // Offline it may take long: a message the MC was asked to take is asked about on return.
    return composer!.mustAnswer() || (composer!.sending() && !offline())
      ? "Your message is still being sent. Try again once it has gone."
      : null;
  };
  const loadBalancing = createLoadBalancingController({
    client,
    store,
    pick: (request) => composer!.pick(request),
    publish: () => {
      if (settingsOpen) publishSettings();
      sections!.relayout();
      palette.sync();
    },
  });
  registerSettingsSections(sections, {
    loadBalancing,
    environments: options.environments
      ? {
          environments: options.environments,
          phase: () => connectionPhase,
          blocked: cannotLeave,
          machines: () => switchable(cluster.state().status),
          switchMachine: (id, on) => dispatch("cluster.switch", { id, on }),
        }
      : null,
    appVersion: options.appVersion ?? null,
    after,
    facts: machineFacts,
    usageView: options.usageView ?? memoryUsageView(),
    connected: () => connectionPhase === "connected",
    diagrams,
    welcome: { store: welcomes, setup },
    serverUpdated: () => updateNotice.check(),
    // An action runs in the open thread's workspace, so only for a thread of its project.
    runProjectAction: (projectId, script) =>
      selectedWorkspace()?.projectId === projectId && terminal.runAction(script),
    removeProject: (projectId) => {
      dispatch("project.remove", { projectId });
    },
    keepsOrganization,
    plugins: {
      view: () => ({
        ...(state.get("plugins") as TuiPluginsState),
        problems,
      }),
      disable: (id) => plugins.disable(id),
      enable: (id) => plugins.enable(id),
      install: (url) => plugins.install(url),
    },
    searchWorkspace: () => {
      const workspace = selectedWorkspace();
      const current = store.getState();
      const projects = current.shell?.projects ?? [];
      if (workspace) {
        const machineId = machineOf(workspace.projectId);
        return { cwd: workspace.cwd, label: workspace.title, machineId };
      }
      const project =
        projects.find((candidate) => candidate.id === soleProjectScope(current)) ??
        (projects.length === 1 ? projects[0] : undefined);
      return project
        ? { cwd: project.workspaceRoot, label: project.title, machineId: project.machineId }
        : null;
    },
    // The file viewer shows the open thread's workspace, and two machines can have the same path.
    openFile: (searched, path, line) => {
      const shown = selectedWorkspace();
      if (shown?.cwd !== searched.cwd) return false;
      if (machineOf(shown.projectId) !== searched.machineId) return false;
      sections!.close();
      return dispatch("files.view", { path, line });
    },
  });
  /** The file in the browser or viewer as what it is in a Space, when the MC counts it so. */
  const fileInSpace = () => {
    const path = files.target();
    const projectId = filesProject;
    if (path === null || projectId === null) return [];
    const project = store.getState().shell?.projects.find((entry) => entry.id === projectId);
    // Offered for what the MC lists in the project's own folder, which is what opens:
    // a page follows the project's copy, never a thread's worktree.
    const kind = project ? space.spaceFileKind(projectId, path) : null;
    if (!project || kind === null) return [];
    const browsing = (state.get("files") as TuiFilesState | undefined)?.cwd ?? null;
    const worktree = browsing !== null && browsing !== project.workspaceRoot;
    return [
      {
        title: openFileTitle(kind, worktree),
        action: "space.openProjectFile",
        payload: { projectId, path },
      },
    ];
  };
  /** The files, Spaces, add-project and terminal entries, as palette commands. */
  const areaCommands = (): PaletteCommand[] =>
    [
      ...addProject.commands(),
      ...files.commands(),
      ...fileInSpace(),
      ...space.commands(),
      ...terminal.commands(),
    ].map((command) => ({
      // An action offered several times (one per editor) is told apart by its title.
      id: "payload" in command ? `${command.action}:${command.title}` : command.action,
      title: command.title,
      ...("keywords" in command && typeof command.keywords === "string" && command.keywords
        ? { keywords: command.keywords }
        : {}),
      action: command.action,
      ...("payload" in command ? { payload: command.payload } : {}),
    }));

  let composer: ReturnType<typeof createComposer> | null = null;
  composer = createComposer({
    keyName,
    pinning,
    client,
    store,
    state,
    effortDisplay: () => effortDisplay,
    page: () => space.prompt(),
    kept: options.kept?.composer,
    mode: () => mode,
    setMode,
    chatWidth: () => layout.chatWidth,
    addProject: () => void addProject.dispatch("project.add", {}),
    pullRequestsOff: (projectId) => hostPluginOffFor(projectId) !== null,
    popover: () => popoverViewport(),
    selectKey: (action) => {
      const layers = (state.get("keybindings") as { layers: Record<string, KeymapLayer> }).layers;
      const chord = effectiveChord(layers, keymapOverrides, "select", action);
      return chord === null ? null : chordHint(chord);
    },
    question: () => threadView.question(),
    childQuestion: () => threadView.childQuestion(),
    declineApprovals: () => threadView.declineApprovals(),
    answers: {
      files: threadView.answerFiles,
      open: threadView.openAnswer,
      attach: threadView.attachToAnswer,
    },
    ask: (spec) => ask.ask(spec),
    onUploads: () => threadView.uploadsChanged(),
    onModels: () => threadView.modelsChanged(),
    openProvider: (instanceId) => dispatch("section.open", { id: "providers", instanceId }),
    startsFresh,
    sideChats,
    inlineImages: (options.inlineImages ?? null) !== null,
    env: options.env ?? { VISUAL: process.env.VISUAL, EDITOR: process.env.EDITOR },
    homeDir: home,
    runEditor: options.runEditor ?? (() => Promise.reject(new Error("no editor runner"))),
    readLocalImage: options.readLocalImage ?? readLocalImageFile,
    openLocalFile: options.openLocalFile ?? openLocalFile,
    ...(options.promptCursorToEnd ? { onTextCompleted: options.promptCursorToEnd } : {}),
    copiedImages: copiedImages.pasted,
    ...(options.pasteAtPromptCursor ? { pasteAtCursor: options.pasteAtPromptCursor } : {}),
    ...(options.editAtPromptCursor ? { editAtCursor: options.editAtPromptCursor } : {}),
    ...(options.decodeImage ? { decodeImage: options.decodeImage } : {}),
    onDraftChange: () => {
      publishSidebar();
      publishPage();
    },
    onInterrupt: (turnId) => threadView.turnInterrupted(turnId),
    offline: () => offline(),
    after,
    nowMs: () => Date.parse(now()),
    environmentId: () => environmentId,
    timestampFormat: () => timestampFormat,
    ...(options.dismissedFallbacks ? { dismissedFallbacks: options.dismissedFallbacks } : {}),
    ...(options.promptStash ? { promptStash: options.promptStash } : {}),
    onRowsChange: (rows) => {
      editorRows = rows;
      publishLayout();
      // A taller prompt can take rows from the drawer.
      terminal.sync();
    },
  });
  const palette = createPalette({
    keyName,
    pinning,
    state,
    viewport: () => popoverViewport(),
    mode: () => mode,
    // Closed over the settings page, the keys are that page's again.
    setMode: (next) =>
      setMode(
        next !== "compose"
          ? next
          : settingsOpen && !sections?.isOpen()
            ? "settings"
            : restingMode(),
      ),
    context: () => {
      const context = composer!.context();
      const detail = store.getState().detail;
      const organized = organizeProjects(store.getState().shell?.projects ?? []);
      return {
        ...context,
        reconnecting: offline(),
        projects: organized.pickable.map((project) => ({
          title: projectLabel(project),
          ...(organized.pinned.has(project.id) ? { hint: "Pinned" } : {}),
          action: "thread.new",
          payload: { projectKey: projectKey(project.id) },
        })),
        hasProposedPlan:
          context.threadId !== null &&
          detail?.id === context.threadId &&
          latestActionableProposedPlan(detail) !== null,
        queueHeld:
          context.threadId !== null &&
          detail?.id === context.threadId &&
          (detail as typeof detail & TuiThreadExtras).queueHeld === true,
        hasQueued:
          context.threadId !== null &&
          detail?.id === context.threadId &&
          detail.messages.some((m) => (m as { queued?: unknown }).queued !== undefined),
        queueMustWait:
          detail?.messages.some(
            (m) => (m as { queued?: TuiQueuedMessage }).queued?.mustWait === true,
          ) ?? false,
        forceStoppable:
          context.threadId !== null &&
          detail?.id === context.threadId &&
          (detail as typeof detail & TuiThreadExtras).runStop?.unresponsive === true,
        allowableHost:
          context.threadId !== null &&
          detail?.id === context.threadId &&
          (detail as typeof detail & TuiThreadExtras).allowableHost?.host,
        resumable:
          context.threadId !== null &&
          detail?.id === context.threadId &&
          (detail as typeof detail & TuiThreadExtras).resumableRunId !== undefined,
        limited:
          context.threadId !== null &&
          limitedRun(
            store.getState().shell?.threads.find((thread) => thread.id === context.threadId),
          ) !== null,
      };
    },
    // After the composer's own entries: thread lifecycle and scope, then the
    // diff, source-control, settings, files, add-project, terminal, cluster and
    // load-balancing entries.
    extraCommands: () => [
      ...threadActions.paletteCommands(),
      ...heavyRuns.commands(),
      ...(composer?.draft() ? [] : sideChats.commands()),
      ...threadView.paletteCommands(),
      ...detailCommands({
        panelOpen: rightPanel === SOURCE_CONTROL_PANEL,
        // A panel the file browser or a page hides is offered to show, not to hide.
        agentsOpen: rightPanel === AGENTS_PANEL && layout.rightPanel.visible,
        hasCheckpoints:
          revertableCheckpoints(store.getState().detail?.checkpoints ?? []).length > 0,
      }),
      ...areaCommands(),
      ...cluster.commands(),
      ...features.commands(),
      ...sections!.commands(),
      ...pluginParts.commands(),
      ...updateNotice.commands(),
      ...loadBalancing.commands(),
      ...statusLog.commands(),
    ],
    run: (action, payload) => {
      dispatch(action, payload);
    },
  });

  const theme = createTuiTheme();
  /**
   * The palette changed under everything already drawn: the bricks follow
   * `Theme.colors`, and every line the host styled is styled again.
   */
  const repaint = () => {
    theme.refresh();
    state.set("theme", tuiThemeState());
    const next = store.getState();
    publishLayout();
    publishSidebar();
    publishPage();
    publishSettings();
    threadView.sync(next, null);
    sourceControl.publish(null, next);
    composer!.sync();
    palette.sync();
    terminal.sync();
    files.sync();
    space.sync();
    addProject.relayout();
    features.sync();
    publishStatus();
  };

  const unknownActions = new Set<string>();
  const dispatch = (action: string, payload?: unknown): boolean => {
    options.trace?.(action, payload);
    return handle(action, payload);
  };
  /**
   * Keymap aliases: the keymap names what a chord does in its mode; these are
   * the host actions that do it. A chord whose action does not apply right
   * now returns false, and its key falls through to the focused input.
   */
  const handleAlias = (action: string): boolean | null => {
    const jump = /^thread\.jump\.([1-9])$/.exec(action);
    if (jump) return handle("thread.jump", { index: Number(jump[1]) });
    if (action.startsWith(PROJECT_ACTION_RUN_PREFIX)) {
      // A shortcut runs its action only in a thread of a project that has it.
      const workspace = selectedWorkspace();
      const script = store
        .getState()
        .shell?.projects.find((project) => project.id === workspace?.projectId)
        ?.scripts?.find((entry) => entry.id === action.slice(PROJECT_ACTION_RUN_PREFIX.length));
      return script
        ? handle("project.action.run", {
            projectId: workspace?.projectId,
            actionId: script.id,
          })
        : false;
    }
    switch (action) {
      case "flows.open":
        return handle("section.open", { id: "flows" });
      case "timeline.pageUp":
        if (threadView.dispatch("approval.page", { by: -1 })) return true;
        return handle("timeline.scroll", { page: -1 });
      case "timeline.pageDown":
        if (threadView.dispatch("approval.page", { by: 1 })) return true;
        return handle("timeline.scroll", { page: 1 });
      case "terminal.focus":
        // Ctrl+P in the prompt reaches the terminal only while it is open.
        if (!terminal.visible()) return false;
        return handle("terminal.focus.toggle");
      case "terminal.grow":
        return handle("terminal.resize", { delta: 2 });
      case "terminal.shrink":
        return handle("terminal.resize", { delta: -2 });
      case "terminal.scroll.pageUp":
        return handle("terminal.scroll", { action: "page-up" });
      case "terminal.scroll.pageDown":
        return handle("terminal.scroll", { action: "page-down" });
      case "terminal.scroll.lineUp":
        return handle("terminal.scroll", { action: "line-up" });
      case "terminal.scroll.lineDown":
        return handle("terminal.scroll", { action: "line-down" });
      case "contextMenu.previous":
        return handle("contextMenu.move", { delta: -1 });
      case "contextMenu.next":
        return handle("contextMenu.move", { delta: 1 });
      case "contextMenu.run":
      case "contextMenu.close": {
        const menu = state.get("contextMenu") as {
          requestId: string;
          items: ReadonlyArray<{ id: string }>;
          selectedIndex: number;
        } | null;
        if (!menu) return true;
        return handle("contextMenu.select", {
          requestId: menu.requestId,
          id: action === "contextMenu.run" ? (menu.items[menu.selectedIndex]?.id ?? null) : null,
        });
      }
      case "files.previous":
        return handle("files.move", { delta: -1 });
      case "files.next":
        return handle("files.move", { delta: 1 });
      case "files.scrollUp":
        return handle("files.page", { delta: -1 });
      case "files.scrollDown":
        return handle("files.page", { delta: 1 });
      case "rightPanel.previous":
        return handle("git.previous");
      case "rightPanel.next":
        return handle("git.next");
      case "rightPanel.activate":
        return handle("git.activate");
      case "userInput.previous":
        return handle("userInput.move", { delta: -1 });
      case "userInput.next":
        return handle("userInput.move", { delta: 1 });
      case "userInput.nextQuestion":
        return handle("userInput.skip", { delta: 1 });
      case "userInput.previousQuestion":
        return handle("userInput.skip", { delta: -1 });
      case "checkpoint.revert.previous":
        return handle("checkpoint.revert.move", { delta: -1 });
      case "checkpoint.revert.next":
        return handle("checkpoint.revert.move", { delta: 1 });
      case "settings.scrollUp":
      case "settings.scrollDown":
        // ChatView scrolls the settings pane by its SCROLL_STEP of 8 rows.
        return scrollPane("settings", action === "settings.scrollUp" ? -8 : 8);
      case "diff.scrollUp":
        return scrollPane("diff", -10);
      case "diff.scrollDown":
        return scrollPane("diff", 10);
      case "project.add.previous":
        return handle("project.add.move", { delta: -1 });
      case "project.add.next":
        return handle("project.add.move", { delta: 1 });
      default:
        return null;
    }
  };
  const handle = (action: string, payload?: unknown): boolean => {
    // What draws in the threads' place brings the threads tab back from a plugin page.
    if (SHOWN_WITH_THE_THREADS.has(action) && pluginParts.selected() !== "") pluginParts.select("");
    if (action === "palette.open") {
      threadActions.closeMenu();
      // Its remove entries follow the members, its load-balancing entries the MC's settings.
      void cluster.refresh();
      void loadBalancing.refresh();
    }
    if (palette.dispatch(action, payload)) return true;
    if (action === "connection.retry") {
      if (offline()) client.retryNow();
      return true;
    }
    // A draft would have nowhere to go: say so instead of opening one.
    if (action === "thread.new" && offline()) {
      store.setStatus("The environment is offline.", "error");
      return true;
    }
    // A draft is written where the conversation is: whatever has that place gives it up.
    if (action === "thread.new" || action === "newThread.open") {
      if (settingsOpen) dispatch("settings.close");
      if (sections!.isOpen()) {
        sections!.close();
        setMode(restingMode());
      }
    }
    // A paste the composer does not take (plain text) is inserted by the prompt.
    if (action === "composer.paste") return composer!.dispatch(action, payload);
    // A comment held by the open question comes off before the prompt's chips.
    // The open question's own comments and files come before the draft's.
    if (
      [
        "composer.context.remove",
        "composer.attachment.remove",
        "composer.attachment.retry",
      ].includes(action) &&
      threadView.dispatch(action, payload)
    )
      return true;
    if (composer!.dispatch(action, payload)) {
      if (action === "composer.providers.changed") agents.accountsChanged();
      return true;
    }
    if (threadActions.dispatch(action, payload)) return true;
    // ↑/↓ walk the approvals only while the prompt is empty (then they edit it).
    if (
      (action === "approval.previous" || action === "approval.next") &&
      ((state.get("composer") as { text?: string } | undefined)?.text ?? "") !== ""
    ) {
      return false;
    }
    const alias = handleAlias(action);
    if (alias !== null) return alias;
    switch (action) {
      case "composer.focus":
        if (pluginParts.selected() !== "") pluginParts.select("");
        palette.dispatch("palette.close");
        composer!.dispatch("select.close");
        // A focused panel gives the keys up with it, so ^X a focuses it again.
        if (rightPanelFocused) setRightPanel(rightPanel, false);
        closeFind();
        setMode("compose");
        return true;
      case "thread.find.open": {
        const threadId = findableThread();
        if (threadId === null) {
          store.setStatus("Show a thread's conversation to find text in it.", "error");
          return true;
        }
        if (rightPanelFocused) handle("rightPanel.blur");
        find!.open(threadId);
        setMode("find");
        return true;
      }
      case "thread.find.type":
        find!.typed(String(payloadField(payload, "text") ?? ""));
        return true;
      case "thread.find.next":
        find!.step(1);
        return true;
      case "thread.find.previous":
        find!.step(-1);
        return true;
      case "thread.find.close":
        closeFind();
        return true;
      case "thread.open": {
        const key = payloadField(payload, "key");
        if (typeof key !== "string") return true;
        const made = payloadField(payload, "made") === true;
        if (!made && !mayShow(store.getState().shell, idFromKey(key))) {
          store.setStatus(NOT_SHOWN, "warning");
          return true;
        }
        const listed = rowsNow().find((row) => row.kind === "thread" && row.id === idFromKey(key));
        const place =
          listed?.kind === "thread" && listed.section === "messages"
            ? store.getState().messageMatches.places.get(listed.id)
            : undefined;
        if (composer!.draft()) composer!.dispatch("newThread.cancel");
        sections!.close();
        // The thread already open keeps its diff, and that the keys.
        setMode(restingMode());
        // A thread a link found before the list has it stays open until the list does.
        if (payloadField(payload, "unlisted") === true) store.openMade(idFromKey(key));
        else store.select({ kind: "thread", id: idFromKey(key) });
        // A search is over once it found the thread; the list scrolls to it.
        if (store.getState().filter !== "") store.setFilter("");
        if (place) threadView.showSaid(idFromKey(key), place);
        return true;
      }
      case "thread.next":
        store.moveThreadSelection(1);
        return true;
      case "thread.previous":
        store.moveThreadSelection(-1);
        return true;
      case "thread.jump": {
        const index = Number(payloadField(payload, "index"));
        if (Number.isInteger(index) && index > 0) store.selectThreadByIndex(index);
        return true;
      }
      case "sidebar.toggle":
        sidebarCollapsed = !sidebarCollapsed;
        publishLayout();
        return true;
      case "sidebar.scope": {
        const key = payloadField(payload, "projectKey");
        const keys = payloadField(payload, "projectKeys");
        store.setProjectScope(
          (Array.isArray(keys) ? keys : [key])
            .filter((entry) => typeof entry === "string")
            .map(idFromKey),
        );
        return true;
      }
      case "sidebar.section.toggle": {
        const section = payloadField(payload, "section");
        if (section === "working" || section === "snoozed" || section === "settled") {
          store.toggleSection(section);
        }
        return true;
      }
      case "sidebar.folder.toggle": {
        const key = payloadField(payload, "key");
        if (typeof key === "string") store.toggleFolder(idFromKey(key));
        return true;
      }
      case "sidebar.more":
        store.loadMore(SIDEBAR_SETTLED_SECTION_ID);
        return true;
      case "sidebar.reserve": {
        // The Sidebar reports the rows it gives to what sits below the list.
        const rows = Math.trunc(Number(payloadField(payload, "rows")));
        if (Number.isFinite(rows) && rows >= 0 && rows !== sidebarReserved) {
          sidebarReserved = rows;
          publishSidebar();
        }
        return true;
      }
      case "sidebar.scroll": {
        // The mouse wheel scrolls the list without moving the selection.
        const by = Number(payloadField(payload, "by"));
        if (Number.isFinite(by)) {
          scrollTop = Math.max(0, scrollTop + Math.trunc(by));
          publishSidebar(false);
        }
        return true;
      }
      case "sidebar.filter.focus":
        setMode("filter");
        return true;
      case "sidebar.filter.set": {
        const query = payloadField(payload, "query");
        store.setFilter(typeof query === "string" ? query : "");
        return true;
      }
      case "sidebar.filter.commit": {
        const { filter, selection } = store.getState();
        const result =
          filter !== "" &&
          rowsNow().find((row) => row.kind === "thread" && row.id === selection?.id);
        // Enter opens the result the selection is on; a filter that found nothing stays.
        if (result) return dispatch("thread.open", { key: threadKey(result.id) });
        setMode(restingMode());
        return true;
      }
      case "sidebar.filter.cancel":
        store.setFilter("");
        setMode(restingMode());
        return true;
      case "clock.tick":
        // Time passing moves nothing: a list the user scrolled away stays where it is.
        publishSidebar(false);
        // It may have been idle long enough by now to offer compacting it.
        composer.relayout();
        // The open thread's snooze may have ended.
        threadView.sync(store.getState(), store.getState());
        return true;
      case "update.notice.dismiss":
        updateNotice.dismiss();
        return true;
      case "clientActivity.renew":
        clientActivity.renew();
        return true;
      case "rightPanel.toggle": {
        const kind = payloadField(payload, "kind");
        const next = typeof kind === "string" ? kind : SOURCE_CONTROL_PANEL;
        if (rightPanel === next) setRightPanel(null, false);
        else setRightPanel(next, true);
        return true;
      }
      // Opens the agents panel with the keys, gives them to it while it shows without, then closes it.
      case "agents.toggle":
        if (rightPanel === AGENTS_PANEL && !rightPanelFocused && layout.rightPanel.visible) {
          setRightPanel(AGENTS_PANEL, true);
          return true;
        }
        return handle("rightPanel.toggle", { kind: AGENTS_PANEL });
      case "agents.close":
        if (rightPanel === AGENTS_PANEL) setRightPanel(null, false);
        return true;
      // Shows the agents panel with the keys, giving it back the pane that hid it.
      case "agents.show":
        if (files.unsaved() === null) {
          space.close();
          sections!.close();
          if (settingsOpen) dispatch("settings.close");
          // A diff or an image in the conversation pane gives it back, whatever has the keys.
          if (threadView.paneReplaced()) {
            dispatch("diff.close");
            dispatch("image.close");
          }
        }
        setRightPanel(AGENTS_PANEL, true);
        return true;
      case "rightPanel.open": {
        const kind = payloadField(payload, "kind");
        setRightPanel(typeof kind === "string" ? kind : SOURCE_CONTROL_PANEL, true);
        return true;
      }
      case "rightPanel.focus":
        setRightPanel(rightPanel ?? SOURCE_CONTROL_PANEL, true);
        return true;
      case "rightPanel.blur":
        // A panel standing in for the conversation closes when it gives the keys back.
        if (layout.rightPanel.asMain) setRightPanel(null, false);
        else setRightPanel(rightPanel, false);
        return true;
      case "rightPanel.close":
        if (rightPanel === null) return true;
        setRightPanel(null, false);
        return true;
      case "section.open":
        // A settings page takes the pane from the overview, the diff and the files.
        if (settingsOpen) dispatch("settings.close");
        dispatch("diff.leave");
        files.close();
        space.close();
        return sections!.dispatch(action, payload);
      case "settings.importSessions":
        return dispatch("section.open", { id: "agentImport" });
      case "settings.loadBalancing":
        return loadBalancing.state() !== null && dispatch("section.open", { id: "loadBalancing" });
      case "settings.environments":
        return (
          options.environments !== undefined && dispatch("section.open", { id: "environments" })
        );
      case "settings.open":
        dispatch("diff.leave");
        sections!.close();
        space.close();
        settingsOpen = true;
        publishSettings();
        void cluster.refresh();
        void loadBalancing.refresh();
        setMode("settings");
        return true;
      case "settings.close":
        settingsOpen = false;
        publishSettings();
        if (mode === "settings") setMode(restingMode());
        // The detail panel comes back.
        publishLayout();
        return true;
      case "terminal.toggle":
        terminal.toggle();
        return true;
      case "timeline.code.run": {
        // A reply's shell block runs like a project script, without becoming the
        // project's last-run script (pingdotgg/t3code#13060).
        const command = payloadField(payload, "command");
        if (
          typeof command === "string" &&
          !terminal.runAction({ name: "Chat code block", command })
        )
          store.setStatus("Open a thread to run a command in its terminal.", "warning");
        return true;
      }
      case "terminal.open":
        terminal.open();
        return true;
      case "terminal.focus.toggle":
        terminal.toggleFocus();
        return true;
      case "terminal.new":
        terminal.newTab();
        return true;
      case "terminal.next":
        terminal.cycle(1);
        return true;
      case "terminal.previous":
        terminal.cycle(-1);
        return true;
      case "terminal.select": {
        const id = payloadField(payload, "id");
        if (typeof id === "string") terminal.select(id);
        return true;
      }
      case "terminal.close": {
        const id = payloadField(payload, "id");
        terminal.close(typeof id === "string" ? id : undefined);
        return true;
      }
      case "terminal.clear":
        terminal.clear();
        return true;
      case "terminal.restart":
        terminal.restart();
        return true;
      case "terminal.copy":
        terminal.copy();
        return true;
      case "terminal.input": {
        const data = payloadField(payload, "data");
        if (typeof data === "string") terminal.input(data);
        return true;
      }
      case "terminal.paste": {
        const text = payloadField(payload, "text");
        if (typeof text === "string") terminal.paste(text);
        return true;
      }
      case "terminal.scroll": {
        const scroll = payloadField(payload, "action");
        if (typeof scroll === "string") terminal.scroll(scroll as TerminalScrollAction);
        return true;
      }
      case "terminal.resize": {
        const height = payloadField(payload, "height");
        const delta = payloadField(payload, "delta");
        if (typeof height === "number") terminal.setHeight(height);
        else if (typeof delta === "number") terminal.resizeBy(delta);
        return true;
      }
      case "layout.popover": {
        const rows = Number(payloadField(payload, "rows"));
        popoverRows = Number.isFinite(rows) ? Math.max(0, Math.floor(rows)) : 0;
        publishLayout();
        return true;
      }
      case "sidebar.list.focus":
        setMode("list");
        return true;
      case "sidebar.list.next":
        store.moveListFocus(1);
        return true;
      case "sidebar.list.previous":
        store.moveListFocus(-1);
        return true;
      case "sidebar.list.in":
        return store.foldList("in");
      case "sidebar.list.out":
        return store.foldList("out");
      case "sidebar.list.menu": {
        // The menu of the folder or thread the list's keys are on.
        const { projectFolders, focusedFolder, selection } = store.getState();
        if (!projectFolders) return false;
        const at = { x: 2, y: 4 };
        if (focusedFolder !== null) {
          return dispatch("project.folder.menu", { ...at, key: projectKey(focusedFolder) });
        }
        return (
          selection?.kind === "thread" &&
          dispatch("thread.menu", { ...at, key: threadKey(selection.id) })
        );
      }
      case "sidebar.list.blur":
        if (mode === "list") setMode(restingMode());
        return true;
      case "pluginTabs.select": {
        const key = payloadField(payload, "key");
        pluginParts.select(typeof key === "string" ? key : "");
        return true;
      }
      case "planner.applyRun":
        return pluginParts.applyRun();
      case "review.publish":
        return pluginParts.publishReview();
      case "review.stop":
        return pluginParts.stopReview();
      // Ctrl+PageDown / Ctrl+PageUp; with no plugin pages they are left to the view.
      case "pluginTabs.leave":
        pluginParts.select("");
        return true;
      case "tabs.next":
        return pluginParts.cycle(1);
      case "tabs.previous":
        return pluginParts.cycle(-1);
      case "plugins.refresh":
        refreshPlugins();
        return true;
      case "plugin.remove": {
        const id = payloadField(payload, "id");
        const port = plugins.port();
        if (typeof id !== "string" || !port) return true;
        port.remove(id);
        refreshPlugins();
        return true;
      }
      case "plugin.load": {
        const file = payloadField(payload, "file");
        const port = plugins.port();
        if (typeof file !== "string" || !port) return true;
        void port.load(file).then(refreshPlugins);
        return true;
      }
      case "plugin.disable":
      case "plugin.enable": {
        const id = payloadField(payload, "id");
        if (typeof id === "string") plugins[action === "plugin.disable" ? "disable" : "enable"](id);
        return true;
      }
      // Asked for and confirmed on the plugins page; a dispatch is taken as confirmed.
      case "plugin.install": {
        const url = payloadField(payload, "url");
        if (typeof url === "string") plugins.install(url);
        return true;
      }
      case "plugin.reload": {
        const file = payloadField(payload, "file");
        if (typeof file === "string") void plugins.reload(file);
        return true;
      }
      case "icons.nerdFont.set": {
        setNerdFont(payloadField(payload, "on") === true);
        repaint();
        return true;
      }
      case "timestampFormat.pick":
        composer!.pick({
          title: "time format",
          options: TIMESTAMP_FORMATS.map((format) => ({
            label: TIMESTAMP_FORMAT_LABELS[format],
            value: format,
          })),
          index: TIMESTAMP_FORMATS.indexOf(timestampFormat),
          onChoose: (value) => handle("timestampFormat.set", { format: value }),
        });
        return true;
      case "timestampFormat.set": {
        const format = TIMESTAMP_FORMATS.find((entry) => entry === payloadField(payload, "format"));
        if (!format) return true;
        timestampFormat = format;
        timestampFormats.save(format);
        threadView.dispatch("timeline.tick", null);
        composer?.sync();
        store.setStatus(`Times → ${TIMESTAMP_FORMAT_LABELS[format]}`, "success");
        return true;
      }
      case "workingSection.toggle": {
        const on = !store.getState().workingShelf;
        workingSections.save(on);
        store.setWorkingShelf(on);
        store.setStatus(
          on ? "Busy threads fold into the Working section." : "Busy threads list with the rest.",
          "success",
        );
        return true;
      }
      case "projectFolders.toggle": {
        const on = !store.getState().projectFolders;
        store.setProjectFolders(on);
        store.setStatus(
          on ? "Active threads list by project." : "Active threads list together.",
          "success",
        );
        return true;
      }
      case "effortDisplay.pick":
        composer!.pick({
          title: "effort display",
          options: EFFORT_DISPLAYS.map((display) => ({
            label: EFFORT_DISPLAY_LABELS[display],
            description:
              display === "bars"
                ? "Rising bars; Max, Ultracode and Ultrathink stay words."
                : "The level's name, such as Extra High.",
            value: display,
          })),
          index: EFFORT_DISPLAYS.indexOf(effortDisplay),
          onChoose: (value) => handle("effortDisplay.set", { display: value }),
        });
        return true;
      case "effortDisplay.set": {
        const display = EFFORT_DISPLAYS.find((entry) => entry === payloadField(payload, "display"));
        if (!display) return true;
        effortDisplay = display;
        effortDisplays.save(display);
        // The status change republishes the composer, whose effort follows.
        store.setStatus(`Effort display → ${EFFORT_DISPLAY_LABELS[display]}`, "success");
        return true;
      }
      case "theme.set": {
        const id = payloadField(payload, "id");
        if (!COLOUR_THEME_CHOICES.some((choice) => choice.id === id)) return true;
        setColourTheme(id as ColourThemeId);
        colourThemes.save({ ...colourThemes.load(), pick: id as ColourThemeId });
        repaint();
        return true;
      }
      // The palette was switched to an environment's theme (`features/appearance.ts`).
      case "theme.repaint":
        repaint();
        return true;
      case "quit":
      case "app.quit":
        options.onQuit?.();
        return true;
      default:
        // The feature areas first: they take over `link.open` from the thread view.
        if (ask.dispatch(action, payload) || features.dispatch(action, payload)) return true;
        if (
          action.startsWith("notification.") &&
          machineFacts.dispatch(action, (payload as { id?: unknown } | null)?.id)
        )
          return true;
        if (threadView.dispatch(action, payload)) return true;
        if (sourceControl.dispatch(action, payload)) return true;
        if (agents.dispatch(action, payload)) return true;
        if (heavyRuns.dispatch(action, payload) || sideChats.dispatch(action)) return true;
        if (files.dispatch(action, payload) || addProject.dispatch(action, payload)) return true;
        if (space.dispatch(action, payload)) return true;
        if (cluster.dispatch(action, payload)) return true;
        if (sections!.dispatch(action, payload)) return true;
        if (loadBalancing.dispatch(action, payload)) return true;
        if (statusLog.dispatch(action)) return true;
        // Known actions that decline when they do not apply (the key falls through).
        if (DECLINABLE_ACTIONS.has(action)) return false;
        if (!unknownActions.has(action)) {
          unknownActions.add(action);
          log(`hal-c2 tui: unknown shell action "${action}"`);
        }
        return false;
    }
  };

  // Moving a thread to another machine asks its questions in the composer's picker.
  const move = createMoveController({
    client,
    store,
    pick: (request) => composer!.pick(request),
    width: () => popoverViewport().width,
  });
  const threadActions = createThreadActions({
    client,
    store,
    state,
    size: () => size,
    rows: () => rowsNow(),
    setMode,
    restingMode,
    settlementSupported: () => settlementSupported,
    autoSettleOptOutSupported: () => autoSettleOptOutSupported,
    visitedTrackingSupported: () => visitedTrackingSupported,
    dismissWoke: (thread) => visits!.dismissWoke(thread),
    environmentId: () => environmentId,
    copyToClipboard: options.copyToClipboard,
    offline: () => offline(),
    now,
    timestampFormat: () => timestampFormat,
    canMove: move.available,
    move: move.start,
    resume: (thread) => void composer!.dispatch("composer.run.resume", { threadId: thread.id }),
    heavyStop: heavyRuns.offered,
    sideChats: () => sideChats,
    pick: (spec) => composer!.pick(spec),
    canFind: () => findableThread() !== null,
    find: () => void dispatch("thread.find.open"),
    facts: machineFacts,
    after,
    pinning,
    attempt: statusLog.attempt,
    dispatch: (action, payload) => void dispatch(action, payload),
  });

  const ask = createAsk({ state, mode: () => mode, setMode: (next) => setMode(next) });
  const features = createFeatures(
    {
      client,
      store,
      machines,
      facts: machineFacts,
      hostPluginOff: openHostPluginOff,
      offline: () => offline(),
      keepsOrganization,
      state,
      mode: () => mode,
      setMode: (next) => setMode(next),
      menu: (spec) => composer!.pick(spec),
      closeMenu: (title) => composer!.closeMenu(title),
      // SelectOverlay's label room (Composer's `selectRows`).
      textWidth: () => Math.max(8, popoverViewport().width - 6),
      ask: (spec) => ask.ask(spec),
      status: (text, kind) => store.setStatus(text, kind),
      attempt: statusLog.attempt,
      keyName,
      keymapOverrides: keymapOverrides,
      copy: (text) => options.copyToClipboard?.(text) === true,
      copyImages: copiedImages.copyImages,
      workspace: () => {
        const workspace = selectedWorkspace();
        if (!workspace) return null;
        const current = store.getState();
        const projectId =
          (current.detail?.id === workspace.threadId ? current.detail.projectId : null) ??
          current.shell?.threads.find((thread) => thread.id === workspace.threadId)?.projectId ??
          null;
        const home = projectId !== null && homeProjects().some((p) => p.id === projectId);
        const worktree = workspace.worktreePath !== null;
        return { threadId: workspace.threadId, projectId, home, worktree, cwd: workspace.cwd };
      },
      nowMs: () => Date.parse(now()),
      after: (ms, run) => after(ms, run),
      showDiff: (review) => threadView.showReview(review),
      addContext: (record) =>
        threadView.addAnswerContext(record) ? "answer" : composer!.addContext(record) && "prompt",
      addCitation: (citation) => composer!.addCitation(citation),
      citations: () => composer!.citations(),
      commentCitation: (id, comment) => composer!.commentCitation(id, comment),
      terminalText: () => terminal.viewportText(),
      onActionRun: (listener) => terminal.onActionRun(listener),
      dispatch: (action, payload) => dispatch(action, payload),
      commandsChanged: () => palette.sync(),
      settingsChanged: () => publishSettings(),
    },
    {
      colourTheme: colourThemes,
      env: options.env ?? { VISUAL: process.env.VISUAL, EDITOR: process.env.EDITOR },
      ...(options.runEditor ? { runEditor: options.runEditor } : {}),
      ...options.features,
    },
  );

  // What a machine says of itself shows in the alerts and in what a thread's menu offers.
  machineFacts.follow(() => {
    threadView.alertsChanged();
    threadView.modelsChanged();
    sourceControl.publish(store.getState(), store.getState());
    features.sync();
    palette.sync();
  });

  // The composer loads the new-thread defaults itself; this is the settlement flag.
  const configAskedAt = Date.parse(now());
  const ready = client.getServerConfig().then(
    (config) => {
      mcClock.home(config, configAskedAt);
      environmentId = config.environment?.environmentId ?? null;
      environmentOs = config.environment?.platform?.os ?? null;
      settlementSupported = config.environment?.capabilities?.threadSettlement === true;
      autoSettleOptOutSupported = config.environment?.capabilities?.threadAutoSettleOptOut === true;
      visitedTrackingSupported = config.environment?.capabilities?.threadVisitedTracking === true;
      projectOrganizationSupported = config.environment?.capabilities?.projectOrganization === true;
      freshSessionsSupported = config.environment?.capabilities?.threadFreshSessions === true;
      publishSidebar();
      // Thread links name an environment: which one is ours changes how they read.
      threadView.sync(store.getState(), store.getState());
    },
    () => {
      // Defaults stay usable while disconnected or on an older server.
    },
  );

  publishLayout();
  publish();
  composer.sync();
  // The key-hint and status row follows whatever it reads from the published state.
  const disposeStatusRow = createRoot((dispose) => {
    createComputed(() => {
      const current = state.get("layout") as TuiLayoutState;
      const hints = state.get("threadHints") as
        | { items: string[]; banner: string | null }
        | undefined;
      const page = state.get("page") as { kind: string } | undefined;
      const layers = (state.get("keybindings") as { layers: Record<string, KeymapLayer> }).layers;
      const paletteChord = (inMode: string) =>
        effectiveChord(layers, keymapOverrides, inMode, "palette.open");
      state.set(
        "statusRow",
        buildStatusRow({
          mainWidth: current.mainWidth,
          status: state.get("status") as TuiStatusState,
          imagePreview: state.get("imageViewer") != null,
          addingProject: (state.get("addProject") as { open?: boolean } | undefined)?.open === true,
          questionBanner: hints?.banner ?? null,
          terminalOpen: current.drawer.open,
          threadHints: hints?.items ?? [],
          sourceControlOpen: current.rightPanel.kind === SOURCE_CONTROL_PANEL,
          working:
            (state.get("composer") as { isRunning?: boolean } | undefined)?.isRunning === true,
          draft: page?.kind === "draft",
          reconnecting: (state.get("connection") as TuiConnectionState).state === "reconnecting",
          pinnedError: (state.get("statusError") as { text: string } | null)?.text ?? null,
          keyName,
          paletteAvailable: paletteChord(state.get("mode") as TuiMode) !== null,
        }),
      );
    });
    return dispose;
  });
  // The keys the QML bricks name in their own text ("" where nothing is bound).
  const disposeKeyHints = createRoot((dispose) => {
    createComputed(() => {
      const named = (key: string | null, text: (key: string) => string, without = "") =>
        key === null ? without : text(key);
      state.set("keyHints", {
        options: named(keyName("palette.open"), (key) => `${key} options`, "options"),
        noThreads: named(
          keyName("thread.new"),
          (key) => `No threads here. Press ${key}.`,
          "No threads here.",
        ),
        scrollEnd: named(keyName("timeline.showEnd"), (key) => ` · ${key}`),
        focusPanel: named(keyName("rightPanel.toggle"), (key) => `${key} focus panel`),
        focusAgents: named(keyName("agents.toggle"), (key) => `${key} focus`),
      });
    });
    return dispose;
  });
  // A rebind from the client renames the keys in what is already on screen.
  let boundLayers: unknown = null;
  const disposeRebind = createRoot((dispose) => {
    createComputed(() => {
      const { layers } = state.get("keybindings") as { layers: unknown };
      const changed = boundLayers !== null && boundLayers !== layers;
      boundLayers = layers;
      if (!changed) return;
      queueMicrotask(() => {
        composer!.sync();
        sideChats.publish();
        threadView.keysChanged();
        terminal.sync();
        features.sync();
        palette.sync();
        updateNotice.check();
        if (settingsOpen) publishSettings();
      });
    });
    return dispose;
  });
  /**
   * Some threads may not be named any more, or may be again (`namingChange`). A page that is open
   * is drawn afresh. What holds the titles it was opened with is closed: the user who hides a
   * thread is about to show their screen.
   */
  const namesChanged = (change: "less" | "more") => {
    if (change === "less") {
      composer!.closeMenu();
      threadActions.closeHidden();
    }
    statusLog.namesChanged();
    publishStatus();
    sections!.namesChanged();
    space.sync();
  };
  let shellSeen = store.getState().shell;
  const unsubscribe = store.subscribe(() => {
    mcClock.follow(store.getState());
    publish();
    if (store.getState().shell !== shellSeen) {
      const change = namingChange(shellSeen, store.getState().shell);
      shellSeen = store.getState().shell;
      if (change !== null) namesChanged(change);
      space.threadsChanged();
    }
    composer!.sync();
    features.sync();
    palette.sync();
    move.sync();
    loadBalancing.sync();
  });
  for (const message of options.startupWarnings ?? []) {
    addProblem({ level: "warning", message, where: null });
  }
  // A server restart reads here as the connection dropping and coming back.
  // What the user was doing (the thread, the draft, open panels) is the
  // host's own state and stays; the status line says what happened. A drop
  // that is over within a second and a half says nothing, as on the desktop.
  let cancelDropNotice: (() => void) | null = null;
  let dropAnnounced = false;
  let refused: string | null = null;
  const sayReconnecting = () => {
    dropAnnounced = true;
    store.setStatus("The server went away; reconnecting…", "busy");
  };
  const unsubscribeConnection = client.subscribeConnection((phase, refusal) => {
    const before = connectionPhase;
    connectionPhase = phase;
    state.set("connection", { state: phase } satisfies TuiConnectionState);
    sections!.relayout();
    if (phase === "reconnecting") {
      space.connectionLost();
      threadView.connectionLost();
      composer!.uploads.connectionLost();
    }
    if (before === "connected" && phase === "reconnecting") {
      cancelDropNotice?.();
      cancelDropNotice = after(RECONNECT_GRACE_MS, () => {
        cancelDropNotice = null;
        sayReconnecting();
      });
    } else if (before === "reconnecting" && phase === "connected") {
      cancelDropNotice?.();
      cancelDropNotice = null;
      if (dropAnnounced) {
        dropAnnounced = false;
        store.setStatus("The server is back; carrying on where you were.", "success");
      }
    }
    // The MC turned this client down: its reason takes the place of "reconnecting…".
    if (refusal !== refused) {
      if (refused !== null) statusLog.withdraw(refused);
      refused = refusal;
      if (refusal !== null) {
        cancelDropNotice?.();
        cancelDropNotice = null;
        dropAnnounced = true;
        store.setStatus(refusal, "error");
      } else if (phase === "reconnecting") {
        sayReconnecting();
      }
    }
    // A report belongs to the socket it was sent on: a new connection sends it again.
    if (phase === "connected") {
      composer!.uploads.connectionBack();
      clientActivity.renew();
      visits?.sync();
      // A diagram the lost connection refused is asked for again.
      diagrams.retry();
      // Whether threads can move depends on the cluster this connection reaches.
      void cluster.refresh();
      followMachines();
      // And the server may have come back on another version.
      updateNotice.check();
    }
  });
  // A machine that joins, leaves or drops is followed as it happens, not when settings next open.
  const unsubscribeCluster = client.subscribeCluster(() => {
    void cluster.refresh();
    followMachines();
    // A machine that was away takes the files meant for it now.
    if (!offline()) composer!.uploads.connectionBack();
  });
  store.start();

  return {
    state,
    dispatch,
    setMode,
    idle: async () => {
      for (;;) {
        await composer!.idle();
        if (requests.size === 0) return;
        await Promise.allSettled(requests);
      }
    },
    resize: (next) => {
      if (next.columns === size.columns && next.rows === size.rows) return;
      size = next;
      state.set("size", size);
      threadView.terminalResized();
      publishLayout();
      publishSidebar();
      terminal.sync();
    },
    Shell: { state, dispatch },
    Theme: theme,
    ready,
    settled: async () => {
      await addProject.settled();
      await files.settled();
      await space.settled();
      await terminal.settled();
      await threadView.settled();
      await cluster.settled();
      await threadActions.settled();
      while (machineReads.size > 0) await Promise.allSettled(machineReads);
      await features.settled();
      await sections!.settled();
      await plugins.settled();
      await pluginParts.settled();
      await updateNotice.settled();
      await loadBalancing.settled();
      await move.settled();
    },
    attachPlugins: (port) => {
      plugins.attach(port);
      if (port.mount) pluginParts.attach({ mount: port.mount });
    },
    reportError: (error, where) =>
      addProblem({
        level: "error",
        message: error instanceof Error ? error.message : String(error),
        where: where ?? null,
      }),
    reportWarning: (message) => addProblem({ level: "warning", message, where: null }),
    kept: () => ({ composer: composer!.kept(), answers: threadView.answers() }),
    destroy: () => {
      sections!.close();
      plugins.dispose();
      pluginParts.dispose();
      disposeStatusRow();
      disposeKeyHints();
      disposeRebind();
      clientActivity.dispose();
      visits?.dispose();
      find?.close();
      unsubscribeConnection();
      cancelDropNotice?.();
      unsubscribeCluster();
      machineFacts.dispose();
      sideChats.dispose();
      worktreeStates.follow([]);
      unsubscribe();
      terminal.dispose();
      space.dispose();
      features.dispose();
      threadView.dispose();
      store.stop();
    },
  };
}

/** How long a dropped connection may take to come back before the status line says so. */
const RECONNECT_GRACE_MS = 1500;

function pageFor(state: StoreState, selectedThreadId: string | null): TuiPageState {
  if (selectedThreadId === null) return { kind: "none" };
  const shellThread = state.shell?.threads.find((thread) => thread.id === selectedThreadId);
  const title = state.detail?.title ?? shellThread?.title ?? "";
  const projectId = state.detail?.projectId ?? shellThread?.projectId;
  const projectTitle =
    state.shell?.projects.find((project) => project.id === projectId)?.title ?? null;
  return {
    kind: "thread",
    key: threadKey(selectedThreadId),
    threadId: selectedThreadId,
    title,
    projectTitle,
  };
}
