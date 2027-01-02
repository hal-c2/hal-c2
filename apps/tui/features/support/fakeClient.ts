import {
  type ClusterInvite,
  type ClusterMember,
  type ClusterStatus,
  DEFAULT_SERVER_SETTINGS,
  type GitActionFailureCta,
  type GitRunStackedActionResult,
  type GitStackedAction,
  type OrchestrationThread,
  type ProjectCloneSnapshot,
  type ServerProvider,
  type TerminalAttachStreamEvent,
  type TerminalMetadataStreamEvent,
  type ThreadPlacementInput,
  type VcsStatusResult,
} from "@hal-c2/contracts";

import type {
  OrchestrationShellSnapshot,
  TuiClient,
  TuiConnectionPhase,
  TuiThreadPage,
} from "../../src/connection.ts";
import { GitActionFailure } from "../../src/gitActions.logic.ts";
import { flattenModelOptions } from "../../src/models.ts";
import { fakeFeatureClient, fakeGitProgress, type FakeServer } from "./fakeFeatureClient.ts";
import { fakeSettingsMc, type FakeSettingsMc } from "./fakeSettingsMc.ts";

// Fixtures and an in-memory TuiClient, shared by the component tests and the
// Gherkin world. Feed it with `connect()` (the default shell snapshot),
// `emitShell(snapshot)` and `emitThread(detail)`.
//
// Every request method is recorded in `calls` (subscriptions and peeks are
// not), so steps assert on what the client was asked. `override(method, fn)`
// swaps one method's behaviour after boot. `workspaceFiles` backs
// `readFileBase64` unless a scenario passes its own.

export const project = {
  id: "p1",
  title: "Project one",
  workspaceRoot: "/workspace/project-one",
  defaultModelSelection: { instanceId: "codex", model: "gpt-5" },
  createdAt: "2026-07-13T00:00:00.000Z",
  updatedAt: "2026-07-13T00:00:00.000Z",
};

export const projectTwo = {
  ...project,
  id: "p2",
  title: "Project two",
  workspaceRoot: "/workspace/project-two",
  defaultModelSelection: { instanceId: "codex", model: "gpt-5-mini" },
};

const reasoning = (defaultId: string) => ({
  id: "reasoningEffort",
  label: "Reasoning",
  type: "select",
  options: ["low", "medium", "high"].map((id) => ({
    id,
    label: id[0]!.toUpperCase() + id.slice(1),
    ...(id === defaultId ? { isDefault: true } : {}),
  })),
});

/**
 * Codex (GPT-5 with effort and a fast-mode switch, GPT-5 Codex defaulting to
 * high effort) and Claude. Pass as `providers` to serve them from `listModels`.
 */
export const PROVIDERS = [
  {
    instanceId: "codex",
    driver: "codex",
    displayName: "Codex",
    enabled: true,
    models: [
      {
        slug: "gpt-5",
        name: "GPT-5",
        isCustom: false,
        capabilities: {
          optionDescriptors: [
            reasoning("medium"),
            { id: "fastMode", label: "Fast mode", type: "boolean" },
          ],
        },
      },
      {
        slug: "gpt-5-codex",
        name: "GPT-5 Codex",
        isCustom: false,
        capabilities: { optionDescriptors: [reasoning("high")] },
      },
    ],
  },
  {
    instanceId: "claude",
    driver: "claude",
    displayName: "Claude",
    enabled: true,
    models: [{ slug: "opus", name: "Opus", isCustom: false, capabilities: null }],
  },
] as unknown as ReadonlyArray<ServerProvider>;

export function thread(activities: OrchestrationThread["activities"] = []): OrchestrationThread {
  return {
    id: "t1",
    projectId: "p1",
    title: "Thread one",
    interactionMode: "default",
    runtimeMode: "full-access",
    branch: "main",
    worktreePath: null,
    updatedAt: "2026-07-13T00:00:00.000Z",
    session: { status: "idle" },
    latestTurn: null,
    messages: [],
    activities,
    checkpoints: [],
    modelSelection: { instanceId: "codex", model: "gpt-5" },
    selectionRevision: 0,
    proposedPlans: [],
    hasMoreActivities: false,
  } as unknown as OrchestrationThread;
}

/** The thread after a change to its selection, its revision moved on when it keeps one. */
export function withSelection(
  detail: OrchestrationThread,
  change: Partial<OrchestrationThread>,
): OrchestrationThread {
  return {
    ...detail,
    ...change,
    ...(detail.selectionRevision === undefined
      ? {}
      : { selectionRevision: detail.selectionRevision + 1 }),
  };
}

export function shell(
  threads: OrchestrationShellSnapshot["threads"] = [
    {
      id: "t1",
      projectId: "p1",
      title: "Thread one",
      updatedAt: "2026-07-13T00:00:00.000Z",
      session: { status: "idle" },
      latestTurn: null,
    },
  ] as unknown as OrchestrationShellSnapshot["threads"],
  projects: OrchestrationShellSnapshot["projects"] = [
    project,
  ] as unknown as OrchestrationShellSnapshot["projects"],
): OrchestrationShellSnapshot {
  return {
    projects,
    threads,
  } as unknown as OrchestrationShellSnapshot;
}

/** One recorded client command: `{ method: "archiveThread", args: ["t1"] }`. */
export interface FakeClientCall {
  readonly method: string;
  readonly args: ReadonlyArray<unknown>;
}

// Streams and cache reads are plumbing, not commands a step asserts on.
const UNRECORDED = new Set([
  "subscribeConnection",
  "subscribeCluster",
  "subscribePeerShell",
  "viewProject",
  "subscribeShell",
  "subscribeThread",
  "peekThread",
  "subscribeVcsStatus",
  "subscribeWorktreeSetup",
  "subscribeProjectClones",
  "subscribeTerminalMetadata",
  "subscribeTerminal",
  "getServerConfig",
  "localPathFor",
  "listModels",
  "listTerminalIds",
  "clusterStatus",
  // The settings pages' calls are kept by `settings` (fakeSettingsMc.ts).
  "mcCall",
  "mcRead",
  "followRefs",
  "subscribeScheduledTasks",
  "subscribeResourceTelemetry",
  "subscribeUsageLimits",
  "subscribeServerSettings",
  "subscribeKeybindings",
  "subscribeProviders",
  "subscribeConfig",
  "subscribeEnvironmentThemes",
  "subscribeAuthAccess",
  "subscribeOpenShellOperation",
  "subscribeMcStream",
  "subscribeSpacePresence",
  "subscribeProviderAuth",
  "subscribeProviderInstall",
  "subscribePlugins",
  "readSettings",
]);

export function fakeClient({
  detail: initialDetail,
  shellSnapshot = shell(),
  sendReply = () => Promise.resolve(undefined),
  respondUserInput = () => Promise.resolve(),
  browseFilesystem = async (partialPath) => ({ parentPath: partialPath, entries: [] }) as never,
  discoverSourceControl = async () =>
    ({ versionControlSystems: [], sourceControlProviders: [] }) as never,
  lookupRepository = async (_provider, repository) =>
    ({
      provider: "github",
      nameWithOwner: repository,
      url: `https://github.com/${repository}`,
      sshUrl: `git@github.com:${repository}.git`,
    }) as never,
  cloneRepository = async (remoteUrl, destinationPath) =>
    ({ cwd: destinationPath, remoteUrl, repository: null }) as never,
  createProject = async () => "p-new" as never,
  createThread = async () => "t-new" as never,
  terminalOpen = async () => {},
  terminalClear = async () => {},
  terminalRestart = async () => {},
  terminalClose = async () => {},
  approve = async () => {},
  setInteractionMode,
  renameThread = async () => {},
  regenerateThreadTitle = async () => {},
  startSideChat = async () => "t-side" as never,
  mergeThreadBack = async () => {},
  moveThreadToCheckout = async () => {},
  setLimitRecovery = async () => {},
  archiveThread = async () => {},
  unarchiveThread = async () => {},
  deleteThread = async () => {},
  settleThread = async () => {},
  unsettleThread = async () => {},
  restoreThreadPlace = async () => {},
  setThreadAutoSettle = async () => {},
  snoozeThread = async () => {},
  unsnoozeThread = async () => {},
  visitThread = async () => {},
  markThreadUnread = async () => {},
  stopSession = async () => {},
  retryWorktreeSetup = async () => true,
  vcsStatus,
  runGitPull,
  getAttachmentUrl = async () => null,
  getAttachmentImage = async () => null,
  readFileBase64,
  providers,
  listRefs = async () =>
    ({
      refs: [
        {
          name: "main",
          current: true,
          isDefault: true,
          worktreePath: null,
        },
      ],
      isRepo: true,
      hasPrimaryRemote: true,
      nextCursor: null,
      totalCount: 1,
    }) as never,
  switchRef = async (_cwd: string, refName: string) => ({ refName }) as never,
  getServerConfig = async () => ({ settings: DEFAULT_SERVER_SETTINGS }) as never,
  // The fake MC runs on this machine.
  localPathFor = async (path: string) => ({ path }),
  listModels = providers
    ? async () => flattenModelOptions(providers)
    : async () =>
        [
          {
            instanceId: "codex",
            model: "gpt-5",
            label: "GPT-5",
            providerLabel: "Codex",
            capabilities: null,
          },
        ] as never,
  listTerminalIds = async () => [],
  implementPlan = async () => {},
  revertCheckpoint = async () => {},
  getTurnDiff = async () => "",
  getFullThreadDiff = async () => "",
  getCommandOutput = async () => ({ output: "", running: false }),
  getFileChangeDiff = async () => "",
  searchThread = async () => ({
    snapshotSequence: 0 as never,
    totalMatches: 0 as never,
    activeIndex: 0 as never,
    match: null,
  }),
  searchMessages = async () => ({ matches: [], unasked: [] }),
  listEntries = async () => [],
  readFile = async () => null,
  hostPlatform = "linux",
  terminalHistory = () => "",
  onTerminalWrite,
}: {
  readonly detail?: OrchestrationThread;
  readonly shellSnapshot?: OrchestrationShellSnapshot;
  readonly sendReply?: TuiClient["sendReply"];
  readonly respondUserInput?: TuiClient["respondUserInput"];
  readonly browseFilesystem?: TuiClient["browseFilesystem"];
  readonly discoverSourceControl?: TuiClient["discoverSourceControl"];
  readonly lookupRepository?: TuiClient["lookupRepository"];
  readonly cloneRepository?: TuiClient["cloneRepository"];
  readonly createProject?: TuiClient["createProject"];
  readonly createThread?: TuiClient["createThread"];
  readonly terminalOpen?: TuiClient["terminalOpen"];
  readonly terminalClear?: TuiClient["terminalClear"];
  readonly terminalRestart?: TuiClient["terminalRestart"];
  readonly terminalClose?: TuiClient["terminalClose"];
  readonly approve?: TuiClient["approve"];
  readonly setInteractionMode?: TuiClient["setInteractionMode"];
  readonly renameThread?: TuiClient["renameThread"];
  readonly regenerateThreadTitle?: TuiClient["regenerateThreadTitle"];
  readonly startSideChat?: TuiClient["startSideChat"];
  readonly mergeThreadBack?: TuiClient["mergeThreadBack"];
  readonly moveThreadToCheckout?: TuiClient["moveThreadToCheckout"];
  readonly setLimitRecovery?: TuiClient["setLimitRecovery"];
  readonly archiveThread?: TuiClient["archiveThread"];
  readonly unarchiveThread?: TuiClient["unarchiveThread"];
  readonly deleteThread?: TuiClient["deleteThread"];
  readonly settleThread?: TuiClient["settleThread"];
  readonly unsettleThread?: TuiClient["unsettleThread"];
  readonly restoreThreadPlace?: TuiClient["restoreThreadPlace"];
  readonly setThreadAutoSettle?: TuiClient["setThreadAutoSettle"];
  readonly snoozeThread?: TuiClient["snoozeThread"];
  readonly unsnoozeThread?: TuiClient["unsnoozeThread"];
  readonly visitThread?: TuiClient["visitThread"];
  readonly markThreadUnread?: TuiClient["markThreadUnread"];
  readonly stopSession?: TuiClient["stopSession"];
  readonly retryWorktreeSetup?: TuiClient["retryWorktreeSetup"];
  readonly vcsStatus?: VcsStatusResult;
  /** Replaces the default pull (which ends as `setGitOutcome` says). */
  readonly runGitPull?: TuiClient["runGitPull"];
  readonly getAttachmentUrl?: TuiClient["getAttachmentUrl"];
  readonly getAttachmentImage?: TuiClient["getAttachmentImage"];
  readonly readFileBase64?: TuiClient["readFileBase64"];
  /** Providers whose usable models `listModels` reports (flattened like the server). */
  readonly providers?: ReadonlyArray<ServerProvider>;
  readonly listRefs?: TuiClient["listRefs"];
  readonly switchRef?: TuiClient["switchRef"];
  readonly getServerConfig?: TuiClient["getServerConfig"];
  readonly localPathFor?: TuiClient["localPathFor"];
  readonly listModels?: TuiClient["listModels"];
  readonly listTerminalIds?: TuiClient["listTerminalIds"];
  readonly implementPlan?: TuiClient["implementPlan"];
  readonly revertCheckpoint?: TuiClient["revertCheckpoint"];
  readonly getTurnDiff?: TuiClient["getTurnDiff"];
  readonly getFullThreadDiff?: TuiClient["getFullThreadDiff"];
  readonly getCommandOutput?: TuiClient["getCommandOutput"];
  readonly getFileChangeDiff?: TuiClient["getFileChangeDiff"];
  readonly searchThread?: TuiClient["searchThread"];
  readonly searchMessages?: TuiClient["searchMessages"];
  readonly listEntries?: TuiClient["listEntries"];
  readonly readFile?: TuiClient["readFile"];
  readonly hostPlatform?: NodeJS.Platform;
  /** History replayed in the snapshot a terminal sends when it is attached. */
  readonly terminalHistory?: (threadId: string, terminalId: string) => string;
  /** Plays the program behind a terminal: sees each write after it is recorded. */
  readonly onTerminalWrite?: (terminal: FakeTerminal, data: string) => void;
} = {}): {
  readonly client: TuiClient;
  /** What the fake MC holds for the feature areas (fakeFeatureClient.ts). */
  readonly server: FakeServer;
  readonly connect: () => void;
  readonly emitShell: (snapshot: OrchestrationShellSnapshot) => void;
  /** The shell snapshot the client last delivered (or will deliver on connect). */
  readonly latestShell: () => OrchestrationShellSnapshot;
  readonly subscribedThreadIds: string[];
  /** The threads something reads live right now. */
  readonly followedThreadIds: () => string[];
  /** Every command the client was asked to run, in order (subscriptions and reads excluded). */
  readonly calls: FakeClientCall[];
  readonly emitTerminalMetadata: (event: TerminalMetadataStreamEvent) => void;
  /** Push live detail to whoever subscribed to that thread. */
  readonly emitThread: (detail: OrchestrationThread, page?: TuiThreadPage) => void;
  /** Replace the git status; delivered now to subscribers and later to new ones (null: none). */
  readonly setVcsStatus: (status: VcsStatusResult | null) => void;
  /** The git mutations in `calls`, in order. */
  readonly gitCalls: ReadonlyArray<FakeGitCall>;
  /** How the next git mutations end (default: they succeed). */
  readonly setGitOutcome: (outcome: FakeGitOutcome) => void;
  /** The diff fetches in `calls`, in order. */
  readonly diffCalls: ReadonlyArray<FakeDiffCall>;
  /** Attached terminals by `threadId:terminalId`, with what they were sent. */
  readonly terminals: Map<string, FakeTerminal>;
  /** Replace one client method (still recorded). */
  /** Swaps a method's behaviour and returns the one it had, for `fn` to fall back on. */
  readonly override: <K extends keyof TuiClient>(method: K, fn: TuiClient[K]) => TuiClient[K];
  /** Workspace files (relative path → bytes) served by the default `readFileBase64`. */
  readonly workspaceFiles: Map<string, Uint8Array>;
  /** The latest detail pushed or peeked for a thread. */
  readonly currentThread: (threadId: string) => OrchestrationThread | null;
  /** Move the connection to a phase (the client starts "connecting"). */
  /** `refusal`: why the MC does not take this client. */
  readonly emitConnection: (phase: TuiConnectionPhase, refusal?: string | null) => void;
  /** The MC's cluster: its members, the invite it hands out, why it refuses a join. */
  readonly cluster: FakeCluster;
  /** The MC behind the settings pages: its methods by wire name, and what was asked. */
  readonly settings: FakeSettingsMc;
  /** The MC says a machine of its cluster came, went or changed. */
  readonly emitCluster: () => void;
} {
  const settings = fakeSettingsMc();
  const cluster: FakeCluster = {
    members: [],
    invite: {
      link: "http://192.168.1.20:3773/pair#token=cluster-invite",
      expiresAt: "2026-09-28T12:05:00Z",
      localOnly: false,
    },
    joinRefusal: null,
    version: null,
    label: "This machine",
    updateRefusals: {},
    heard: {},
  };
  const clusterStatus = (): ClusterStatus => ({
    clustered: true,
    id: "env-local",
    label: cluster.label,
    mc: "hal-c2-env-local",
    addresses: ["192.168.1.20:47730"],
    ...(cluster.version === null ? {} : { version: cluster.version }),
    members: cluster.members,
  });
  let connectionPhase: TuiConnectionPhase = "connecting";
  let connectionRefusal: string | null = null;
  let latestShell = shellSnapshot;
  const connectionSubscribers = new Set<
    (phase: TuiConnectionPhase, refusal: string | null) => void
  >();
  const clusterSubscribers = new Set<() => void>();
  const terminals = new Map<string, FakeTerminal>();
  const terminalFor = (threadId: string, terminalId: string): FakeTerminal => {
    const key = `${threadId}:${terminalId}`;
    let terminal = terminals.get(key);
    if (!terminal) {
      terminal = {
        threadId,
        terminalId,
        attach: null,
        attachCount: 0,
        writes: [],
        listener: null,
        emit: (event) => terminal!.listener?.(event),
      };
      terminals.set(key, terminal);
    }
    return terminal;
  };
  let shellSubscriber: ((snapshot: OrchestrationShellSnapshot) => void) | null = null;
  let terminalMetadataSubscriber: ((event: TerminalMetadataStreamEvent) => void) | null = null;
  const subscribedThreadIds: string[] = [];
  // As the real client's, a thread can have several readers at once.
  const threadSubscribers = new Map<
    string,
    Set<(thread: OrchestrationThread, page: TuiThreadPage) => void>
  >();
  const details = new Map<string, OrchestrationThread>();
  if (initialDetail) details.set(initialDetail.id, initialDetail);
  const workspaceFiles = new Map<string, Uint8Array>();
  const currentThread = (threadId: string) => details.get(threadId) ?? null;
  const emitThread = (
    next: OrchestrationThread,
    page: TuiThreadPage = { hasMore: false, loadingOlder: false },
  ) => {
    details.set(next.id, next);
    for (const tell of [...(threadSubscribers.get(next.id) ?? [])]) tell(next, page);
  };
  // The server echoes a thread setting back through the live detail, a step on in
  // its selection revision (an MC that keeps one), before it answers with that
  // revision, as the shell update can beat the reply.
  const echo =
    (patch: (mode: never) => Partial<OrchestrationThread>) =>
    async (threadId: string, mode: never): Promise<number | undefined> => {
      const current = details.get(threadId);
      if (!current) return undefined;
      const next = withSelection(current, patch(mode));
      emitThread(next);
      return next.selectionRevision;
    };
  let currentVcsStatus: VcsStatusResult | null = vcsStatus ?? null;
  const vcsSubscribers = new Set<(status: VcsStatusResult) => void>();
  let gitOutcome: FakeGitOutcome = { kind: "succeed" };
  const settleGit = <T>(value: T): Promise<T> => {
    const outcome = gitOutcome;
    if (outcome.kind === "hang") return new Promise<T>(() => {});
    if (outcome.kind === "fail")
      return Promise.reject(new GitActionFailure(outcome.message, outcome.remedy ?? null));
    return Promise.resolve(value);
  };
  const feature = fakeFeatureClient({
    get: () => latestShell,
    push: (snapshot) => {
      latestShell = snapshot;
      shellSubscriber?.(snapshot);
    },
    vcs: () => currentVcsStatus,
    setVcs: (status) => {
      currentVcsStatus = status;
      for (const subscriber of vcsSubscribers) subscriber(status);
    },
  });
  let uploaded = 0;
  const client = {
    ...feature.client,
    ...settings.client,
    hostPlatform,
    subscribeConnection: (onPhase: (phase: TuiConnectionPhase, refusal: string | null) => void) => {
      connectionSubscribers.add(onPhase);
      onPhase(connectionPhase, connectionRefusal);
      return () => {
        connectionSubscribers.delete(onPhase);
      };
    },
    retryNow: () => {},
    subscribeCluster: (onChange: () => void) => {
      clusterSubscribers.add(onChange);
      return () => {
        clusterSubscribers.delete(onChange);
      };
    },
    subscribePeerShell: (
      environmentId: string,
      onSnapshot: (snapshot: OrchestrationShellSnapshot) => void,
    ) => {
      const heard = cluster.heard[environmentId];
      if (heard) onSnapshot(heard);
      return () => {};
    },
    viewProject: () => {},
    dispose: async () => {},
    browseFilesystem,
    discoverSourceControl,
    clusterStatus: async () => clusterStatus(),
    clusterInvite: async () => cluster.invite,
    // Joining adds the machine the link points at.
    clusterJoin: async (link: string) => {
      if (cluster.joinRefusal) throw new Error(cluster.joinRefusal);
      const label = new URL(link).hostname;
      cluster.members = [
        ...cluster.members,
        { id: `env-${label}`, label, addresses: [`${label}:47730`], connected: true },
      ];
      return clusterStatus();
    },
    clusterRemove: async (id: string) => {
      cluster.members = cluster.members.filter((member) => member.id !== id);
      return clusterStatus();
    },
    // Off, a member stays listed and is out of reach; on, it is reached again.
    clusterSwitch: async (id: string, on: boolean) => {
      cluster.members = cluster.members.map((member) =>
        member.id === id ? { ...member, off: !on, connected: on } : member,
      );
      return clusterStatus();
    },
    // Each connected member on another version takes this one, or says why not.
    clusterUpdate: async () => {
      const version = cluster.version ?? "";
      const behind = cluster.members.filter(
        (member) => member.connected && member.version && member.version !== version,
      );
      const members = behind.map((member) => ({
        id: member.id,
        label: member.label,
        from: member.version ?? null,
        outcome: cluster.updateRefusals[member.label] ?? "updated",
      }));
      cluster.members = cluster.members.map((member) =>
        members.some((update) => update.id === member.id && update.outcome === "updated")
          ? { ...member, version }
          : member,
      );
      return { version, members };
    },
    // A machine on its own: the environment (environment.ts) plays a cluster's moves.
    moveDestinations: async () => [],
    moveThread: async () => {
      throw new Error("This machine is not in a cluster.");
    },
    // Alone, a thread starts where the user picked; the environment plays the MC's choosing.
    placeThread: async ({ environmentId, projectId }: ThreadPlacementInput) => ({
      environmentId,
      projectId,
    }),
    readSettings: async () => ({ settings: {}, version: 0 }),
    writeSettings: async () => true,
    lookupRepository,
    cloneRepository,
    subscribeShell: (onSnapshot: (snapshot: OrchestrationShellSnapshot) => void) => {
      shellSubscriber = onSnapshot;
      // Connected before anyone listened: the subscriber gets the snapshot right away.
      if (connectionPhase === "connected") onSnapshot(latestShell);
      return () => {
        shellSubscriber = null;
      };
    },
    subscribeThread: (
      threadId: string,
      onThread: (thread: OrchestrationThread, page: TuiThreadPage) => void,
    ) => {
      subscribedThreadIds.push(threadId);
      const readers = threadSubscribers.get(threadId) ?? new Set();
      threadSubscribers.set(threadId, readers.add(onThread));
      return () => {
        readers.delete(onThread);
        if (readers.size === 0 && threadSubscribers.get(threadId) === readers) {
          threadSubscribers.delete(threadId);
        }
      };
    },
    peekThread: (threadId: string) => details.get(threadId) ?? null,
    readSettledThreads: async () => [],
    findThread: async () => "missing",
    subscribeVcsStatus: (_cwd: string, onStatus: (status: VcsStatusResult) => void) => {
      vcsSubscribers.add(onStatus);
      if (currentVcsStatus) onStatus(currentVcsStatus);
      return () => {
        vcsSubscribers.delete(onStatus);
      };
    },
    subscribeWorktreeSetup: () => () => {},
    // The MC answers with the clones it runs, which is none here.
    subscribeProjectClones: (
      _cwd: string,
      onClones: (clones: ReadonlyArray<ProjectCloneSnapshot>) => void,
    ) => {
      onClones([]);
      return () => {};
    },
    subscribeTerminalMetadata: (onEvent: (event: TerminalMetadataStreamEvent) => void) => {
      terminalMetadataSubscriber = onEvent;
      return () => {
        terminalMetadataSubscriber = null;
      };
    },
    sendReply,
    // Each upload is its own pending attachment, as the MC names them.
    uploadFile: async () => `pending-${(uploaded += 1)}`,
    discardUpload: async () => {},
    respondUserInput,
    implementPlan,
    revertCheckpoint,
    loadOlderThreadTurns: () => true,
    getTurnDiff,
    getFullThreadDiff,
    getCommandOutput,
    getFileChangeDiff,
    searchThread,
    searchMessages,
    createProject,
    createNewProject: async (name: string) => ({
      projectId: "p-new" as never,
      workspaceRoot: `/projects/${name}`,
    }),
    createThread,
    listEntries,
    searchFiles: async () => ({ paths: [], truncated: false }),
    // Searches what `listEntries` gives now, so a step says once what the workspace holds.
    searchEntries: async (cwd: string, query: string, limit: number) => {
      const entries = await (impls.listEntries as TuiClient["listEntries"])(cwd);
      const needle = query.toLowerCase();
      return entries.filter(({ path }) => path.toLowerCase().includes(needle)).slice(0, limit);
    },
    readFile,
    subscribeTerminal: (
      input: Parameters<TuiClient["subscribeTerminal"]>[0],
      onEvent: (event: TerminalAttachStreamEvent) => void,
    ) => {
      const terminal = terminalFor(input.threadId, input.terminalId);
      terminal.attach = input;
      terminal.attachCount += 1;
      terminal.listener = onEvent;
      // The server answers an attach with the session's snapshot.
      onEvent({
        type: "snapshot",
        threadId: input.threadId,
        terminalId: input.terminalId,
        createdAt: "2026-07-13T00:00:00.000Z",
        snapshot: {
          threadId: input.threadId,
          terminalId: input.terminalId,
          cwd: input.cwd,
          worktreePath: input.worktreePath,
          status: "running",
          pid: 1,
          history: terminalHistory(input.threadId, input.terminalId),
          exitCode: null,
          exitSignal: null,
          updatedAt: "2026-07-13T00:00:00.000Z",
        },
      } as unknown as TerminalAttachStreamEvent);
      return () => {
        if (terminal.listener === onEvent) terminal.listener = null;
      };
    },
    terminalWrite: async (threadId: string, terminalId: string, data: string) => {
      const terminal = terminalFor(threadId, terminalId);
      terminal.writes.push(data);
      onTerminalWrite?.(terminal, data);
    },
    terminalResize: async () => {},
    terminalOpen,
    terminalClear,
    terminalRestart,
    setInteractionMode:
      setInteractionMode ?? echo((interactionMode) => ({ interactionMode }) as never),
    setRuntimeMode: echo((runtimeMode) => ({ runtimeMode }) as never),
    setThreadModel: echo((modelSelection) => ({ modelSelection }) as never) as never,
    interrupt: async () => true,
    // Every fake thread has a run to stop unless a step says otherwise.
    interruptibleRun: async (threadId: string) => `run-${threadId}`,
    stopWithoutRun: async () => {},
    stopSubagent: async () => {},
    resumeQueue: async () => {},
    allowSandboxHost: async () => {},
    sendQueuedNow: async () => {},
    editQueued: async () => {},
    removeQueued: async () => {},
    forceStop: async () => {},
    resumeRun: async () => {},
    renameThread,
    regenerateThreadTitle,
    startSideChat,
    mergeThreadBack,
    moveThreadToCheckout,
    setLimitRecovery,
    archiveThread,
    unarchiveThread,
    deleteThread,
    settleThread,
    unsettleThread,
    restoreThreadPlace,
    setThreadAutoSettle,
    snoozeThread,
    unsnoozeThread,
    visitThread,
    markThreadUnread,
    stopSession,
    retryWorktreeSetup,
    terminalClose,
    approve,
    listTerminalIds,
    listModels,
    getServerConfig,
    localPathFor,
    listRefs,
    followRefs: () => () => {},
    switchRef,
    getAttachmentUrl,
    getAttachmentImage,
    readFileBase64:
      readFileBase64 ??
      (async (_cwd: string, relativePath: string) => {
        const bytes = workspaceFiles.get(relativePath);
        if (!bytes) return null;
        return {
          contents: Buffer.from(bytes).toString("base64"),
          byteLength: bytes.byteLength,
          truncated: false,
        };
      }),
    // The server streams each phase and hook as it runs them, then the outcome.
    runGitStackedAction: (
      input: Parameters<TuiClient["runGitStackedAction"]>[0],
      onProgress?: Parameters<TuiClient["runGitStackedAction"]>[1],
    ) => {
      for (const event of fakeGitProgress(input)) onProgress?.(event);
      return settleGit(gitOutcome.kind === "succeed" ? (gitOutcome.result ?? null) : null);
    },
    // One machine: a scenario with several overrides it.
    onMachine: () => undefined,
    runGitPull: (cwd: string) => (runGitPull ? runGitPull(cwd) : settleGit(undefined)),
  } as unknown as TuiClient;
  const calls: FakeClientCall[] = [];
  // `impls` holds the behaviour (override swaps it); `recorded` is what the host calls.
  const impls = client as unknown as Record<string, unknown>;
  const recorded = { ...impls } as Record<string, unknown>;
  for (const [method, impl] of Object.entries(impls)) {
    if (typeof impl !== "function") continue;
    const unrecorded = UNRECORDED.has(method);
    recorded[method] = (...args: unknown[]) => {
      if (!unrecorded) calls.push({ method, args });
      return (impls[method] as (...values: unknown[]) => unknown)(...args);
    };
  }
  return {
    client: recorded as unknown as TuiClient,
    server: feature.server,
    calls,
    connect: () => {
      connectionPhase = "connected";
      latestShell = shellSnapshot;
      for (const onPhase of connectionSubscribers) onPhase(connectionPhase, connectionRefusal);
      shellSubscriber?.(shellSnapshot);
    },
    latestShell: () => latestShell,
    emitShell: (snapshot) => {
      latestShell = snapshot;
      shellSubscriber?.(snapshot);
    },
    subscribedThreadIds,
    followedThreadIds: () => [...threadSubscribers.keys()],
    emitTerminalMetadata: (event) => terminalMetadataSubscriber?.(event),
    terminals,
    emitThread,
    setVcsStatus: (status) => {
      currentVcsStatus = status;
      if (status) for (const subscriber of vcsSubscribers) subscriber(status);
    },
    get gitCalls() {
      return calls.flatMap((call): FakeGitCall[] => {
        if (call.method === "runGitStackedAction") {
          const input = call.args[0] as Parameters<TuiClient["runGitStackedAction"]>[0];
          return [{ method: "runGitStackedAction", ...input }];
        }
        if (call.method === "runGitPull") {
          return [{ method: "runGitPull", cwd: call.args[0] as string }];
        }
        return [];
      });
    },
    setGitOutcome: (outcome) => {
      gitOutcome = outcome;
    },
    get diffCalls() {
      return calls.flatMap((call): FakeDiffCall[] =>
        call.method === "getTurnDiff" || call.method === "getFullThreadDiff"
          ? [
              {
                method: call.method,
                threadId: call.args[0] as string,
                toTurnCount: call.args[1] as number,
              },
            ]
          : [],
      );
    },
    override: (method, fn) => {
      const had = impls[method] as typeof fn;
      impls[method] = fn;
      return had;
    },
    workspaceFiles,
    currentThread,
    cluster,
    settings,
    emitCluster: () => {
      for (const subscriber of clusterSubscribers) subscriber();
    },
    emitConnection: (phase, refusal = null) => {
      connectionPhase = phase;
      connectionRefusal = refusal;
      for (const onPhase of connectionSubscribers) onPhase(phase, refusal);
    },
  };
}

export interface FakeCluster {
  members: ClusterMember[];
  invite: ClusterInvite;
  /** The MC's reason for refusing a join; null joins. */
  joinRefusal: string | null;
  /** The version this machine runs, null when the MC does not say. */
  version: string | null;
  /** The name this machine goes by (`HalC2.Environment.label/0`). */
  label: string;
  /** Why a member cannot take this machine's version, by label. */
  updateRefusals: Record<string, string>;
  /** What the MC last heard of each member's projects and threads, by environment. */
  heard: Record<string, OrchestrationShellSnapshot>;
}

export type FakeGitCall =
  | {
      readonly method: "runGitStackedAction";
      readonly cwd: string;
      readonly action: GitStackedAction;
      readonly commitMessage?: string;
      readonly featureBranch?: boolean;
      readonly filePaths?: ReadonlyArray<string>;
    }
  | { readonly method: "runGitPull"; readonly cwd: string };

export type FakeGitOutcome =
  | { readonly kind: "succeed"; readonly result?: GitRunStackedActionResult }
  /** `remedy` is what the MC offers to fix it (action_failed's `cta`). */
  | { readonly kind: "fail"; readonly message: string; readonly remedy?: GitActionFailureCta }
  /** Never settles: the action stays running. */
  | { readonly kind: "hang" };

export interface FakeDiffCall {
  readonly method: "getTurnDiff" | "getFullThreadDiff";
  readonly threadId: string;
  readonly toTurnCount: number;
}

/** One attached terminal session in the fake: what it was attached with and sent. */
export interface FakeTerminal {
  readonly threadId: string;
  readonly terminalId: string;
  attach: Parameters<TuiClient["subscribeTerminal"]>[0] | null;
  attachCount: number;
  /** Bytes written to the PTY (keys and pastes). */
  readonly writes: string[];
  listener: ((event: TerminalAttachStreamEvent) => void) | null;
  /** Push a stream event to the attached client, if any. */
  readonly emit: (event: TerminalAttachStreamEvent) => void;
}
