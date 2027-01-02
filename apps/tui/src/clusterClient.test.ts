import { describe, expect, it } from "bun:test";

import type { ClusterMember, ClusterStatus } from "@hal-c2/contracts";

import { filesOnMachine, makeClusterClient } from "./clusterClient.ts";
import { withWhatIsAsked } from "./orchestrationV2Adapter.ts";
import {
  makeTuiClient,
  type OrchestrationShellSnapshot,
  type TuiClient,
  type TuiConnectionPhase,
  type TuiRuntime,
} from "./connection.ts";

interface Row {
  readonly id: string;
  readonly [field: string]: unknown;
}

const shell = (
  projects: ReadonlyArray<Row>,
  threads: ReadonlyArray<Row>,
): OrchestrationShellSnapshot => ({ projects, threads }) as unknown as OrchestrationShellSnapshot;

/** One machine's client: the test pushes its shell and reads what was asked of it. */
function machine(name: string, status?: () => ClusterStatus) {
  let onShell: ((snapshot: OrchestrationShellSnapshot) => void) | null = null;
  let onPhase: ((phase: TuiConnectionPhase) => void) | null = null;
  let onSettings: ((settings: unknown) => void) | null = null;
  const onPeers = new Map<string, (snapshot: OrchestrationShellSnapshot) => void>();
  const calls: string[] = [];
  const threadSubs = new Set<string>();
  const onThreads = new Map<string, (thread: Row) => void>();
  const onTerminals = new Set<(event: unknown) => void>();
  // Whether paths are hosted here, and what its pull request answers wait for.
  const local = { here: true, answers: Promise.resolve() };
  const capabilities = { projectOrganization: false, threadFreshSessions: false };
  const client = {
    subscribeShell: (callback: typeof onShell) => {
      onShell = callback;
      return () => {
        onShell = null;
      };
    },
    subscribeServerSettings: (callback: typeof onSettings) => {
      onSettings = callback;
      return () => {
        onSettings = null;
      };
    },
    subscribePeerShell: (
      environmentId: string,
      callback: (snapshot: OrchestrationShellSnapshot) => void,
    ) => {
      onPeers.set(environmentId, callback);
      return () => onPeers.delete(environmentId);
    },
    subscribeConnection: (callback: typeof onPhase) => {
      onPhase = callback;
      return () => {};
    },
    subscribeThread: (threadId: string, onThread: (thread: Row) => void) => {
      threadSubs.add(threadId);
      onThreads.set(threadId, onThread);
      return () => threadSubs.delete(threadId);
    },
    createThread: (input: { readonly projectId: string }) => {
      calls.push(`createThread ${input.projectId}`);
      return Promise.resolve("created");
    },
    // Balancing is off: the MC answers the machine and project it was asked about.
    placeThread: (input: { readonly environmentId: string; readonly projectId: string }) => {
      calls.push(`placeThread ${input.environmentId} ${input.projectId}`);
      return Promise.resolve({ environmentId: input.environmentId, projectId: input.projectId });
    },
    moveThread: (input: { readonly threadId: string; readonly machine: string }) => {
      calls.push(`moveThread ${input.threadId} ${input.machine}`);
      return Promise.resolve({ status: "moved", environmentId: input.machine, projectId: "p1" });
    },
    clusterStatus: () =>
      status ? Promise.resolve(status()) : Promise.reject(new Error("no cluster")),
    clusterSwitch: (id: string, on: boolean) => {
      calls.push(`clusterSwitch ${id} ${on}`);
      return Promise.resolve(status!());
    },
    findThread: (threadId: string, _environmentId: string, signal?: AbortSignal) => {
      calls.push(`find ${threadId}`);
      if (signal?.aborted) return Promise.reject(signal.reason);
      return Promise.resolve("open");
    },
    startSideChat: (threadId: string) => {
      calls.push(`startSideChat ${threadId}`);
      return Promise.resolve(`side-of-${threadId}`);
    },
    readSettledThreads: (ask: unknown) => {
      calls.push(`readSettled ${JSON.stringify(ask)}`);
      return local.answers;
    },
    interrupt: (threadId: string) => {
      calls.push(`interrupt ${threadId}`);
      return Promise.resolve();
    },
    searchThread: (input: { readonly threadId: string; readonly query: string }) => {
      calls.push(`searchThread ${input.threadId} ${input.query}`);
      return Promise.resolve({ totalMatches: 0 });
    },
    searchMessages: (query: string) => {
      calls.push(`searchMessages ${query}`);
      const matches = [{ threadId: `on-${name}`, snippet: query }];
      return local.answers.then(() => ({ matches, unasked: [] }));
    },
    getServerConfig: () => {
      calls.push("getServerConfig");
      return Promise.resolve({ availableEditors: [], environment: { capabilities } });
    },
    getAttachmentUrl: (id: string, file?: { readonly fileName: string }) =>
      Promise.resolve(`https://${name}/${id}${file ? `?${file.fileName}` : ""}`),
    listRefs: (cwd: string) => {
      calls.push(`listRefs ${cwd}`);
      return Promise.resolve([]);
    },
    followRefs: (cwd: string) => {
      calls.push(`followRefs ${cwd}`);
      return () => {};
    },
    subscribeProjectClones: (_cwd: string, onClones: (clones: ReadonlyArray<unknown>) => void) => {
      onClones([{ projectId: "p1", phase: "running" }]);
      return () => {};
    },
    preparePullRequest: (input: { readonly cwd: string; readonly reference: string }) => {
      calls.push(`preparePullRequest ${input.cwd} ${input.reference}`);
      return Promise.resolve({});
    },
    writeFile: (cwd: string, relativePath: string) => {
      calls.push(`writeFile ${cwd} ${relativePath}`);
      return Promise.resolve();
    },
    // Hosted here unless the test says otherwise; asked about a member, the MC
    // answers the folder it keeps for it.
    localPathFor: (path: string, environmentId?: string) => {
      calls.push(environmentId ? `localPathFor ${path} ${environmentId}` : `localPathFor ${path}`);
      if (!local.here) return Promise.resolve({ problem: "elsewhere" });
      return Promise.resolve({
        path: environmentId ? `/machines/${environmentId}${path}` : path,
      });
    },
    updateProject: (projectId: string, change: { readonly title?: string }) => {
      calls.push(`updateProject ${projectId} ${change.title}`);
      return Promise.resolve();
    },
    deleteProject: (projectId: string) => {
      calls.push(`deleteProject ${projectId}`);
      return Promise.resolve();
    },
    linkedThreads: (ref: { readonly projectId: string; readonly number: number }) => {
      calls.push(`linkedThreads ${ref.projectId} ${ref.number}`);
      return Promise.resolve({ threads: [{ id: "beta", projectId: ref.projectId }] });
    },
    linkPullRequest: (threadId: string, link: { readonly number: number }) => {
      calls.push(`linkPullRequest ${threadId} ${link.number}`);
      return Promise.resolve();
    },
    unlinkPullRequest: (threadId: string, link: { readonly number: number }) => {
      calls.push(`unlinkPullRequest ${threadId} ${link.number}`);
      return Promise.resolve();
    },
    watchPullRequest: (threadId: string, link: { readonly number: number }, watching: boolean) => {
      calls.push(`watchPullRequest ${threadId} ${link.number} ${watching}`);
      return Promise.resolve();
    },
    createWorktree: (cwd: string, base: string, name: string) => {
      calls.push(`createWorktree ${cwd} ${base} ${name}`);
      return Promise.resolve({});
    },
    removeWorktree: (cwd: string, path: string) => {
      calls.push(`removeWorktree ${cwd} ${path}`);
      return Promise.resolve();
    },
    listPullRequests: (projectId: string, options?: { state?: string; query?: string }) => {
      calls.push(
        ["listPullRequests", projectId, options?.state, options?.query].filter(Boolean).join(" "),
      );
      return local.answers.then(() => ({
        entries: [{ projectId, number: 42 }],
        errors: [{ projectId, message: "rate limited" }],
        providers: [],
      }));
    },
    pullRequestDetail: (ref: { readonly projectId: string; readonly number: number }) => {
      calls.push(`pullRequestDetail ${ref.projectId} ${ref.number}`);
      return local.answers.then(() => ({ projectId: ref.projectId, number: ref.number }));
    },
    runPullRequestAction: (input: { readonly projectId: string; readonly action: string }) => {
      calls.push(`runPullRequestAction ${input.projectId} ${input.action}`);
      return Promise.resolve();
    },
    uploadFile: (_machineId: string | null, file: { readonly name: string }) => {
      calls.push(`uploadFile ${file.name}`);
      return Promise.resolve(`pending on ${name}`);
    },
    discardUpload: (_machineId: string | null, attachmentId: string) => {
      calls.push(`discardUpload ${attachmentId}`);
      return Promise.resolve();
    },
    snoozeThread: (threadId: string, until: string) => {
      calls.push(`snoozeThread ${threadId} ${until}`);
      return Promise.resolve();
    },
    terminalOpen: (input: { readonly threadId: string }) => {
      calls.push(`terminalOpen ${input.threadId}`);
      return Promise.resolve();
    },
    createProject: (workspaceRoot: string) => {
      calls.push(`createProject ${workspaceRoot}`);
      return Promise.resolve("p-new");
    },
    createNewProject: (name: string) => {
      calls.push(`createNewProject ${name}`);
      return Promise.resolve({ projectId: "p-new", workspaceRoot: `/projects/${name}` });
    },
    browseFilesystem: (partialPath: string) => {
      calls.push(`browseFilesystem ${partialPath}`);
      return Promise.resolve({ parentPath: partialPath, entries: [] });
    },
    branchCommits: (cwd: string) => {
      calls.push(`branchCommits ${cwd}`);
      return Promise.resolve({ commits: [], truncated: false, baseRef: null });
    },
    commitDiff: (cwd: string, sha: string) => {
      calls.push(`commitDiff ${cwd} ${sha}`);
      return Promise.resolve(null);
    },
    commitLink: (cwd: string, url: string) => {
      calls.push(`commitLink ${cwd} ${url}`);
      return Promise.resolve(null);
    },
    publishRepository: (input: { readonly cwd: string }) => {
      calls.push(`publishRepository ${input.cwd}`);
      return Promise.resolve({});
    },
    discoverSourceControl: () => {
      calls.push("discoverSourceControl");
      return Promise.resolve({});
    },
    runGitStackedAction: (
      input: { readonly cwd: string },
      onProgress?: (event: string) => void,
    ) => {
      calls.push(`runGitStackedAction ${input.cwd}`);
      onProgress?.(`${name} commits`);
      return Promise.resolve(null);
    },
    runGitPull: (cwd: string) => {
      calls.push(`runGitPull ${cwd}`);
      return Promise.resolve();
    },
    refreshVcsStatus: (cwd: string) => {
      calls.push(`refreshVcsStatus ${cwd}`);
      return Promise.resolve(null);
    },
    subscribeVcsStatus: (cwd: string) => {
      calls.push(`subscribeVcsStatus ${cwd}`);
      return () => {};
    },
    subscribeTerminalMetadata: (onEvent: (event: unknown) => void) => {
      onTerminals.add(onEvent);
      return () => onTerminals.delete(onEvent);
    },
    dispose: () => {
      calls.push("dispose");
      return Promise.resolve();
    },
  } as unknown as TuiClient;
  return {
    name,
    client,
    calls,
    threadSubs,
    local,
    capabilities,
    pushSettings: (settings: unknown) => onSettings?.(settings),
    pushShell: (snapshot: OrchestrationShellSnapshot) => onShell?.(snapshot),
    /** What this machine's MC last heard of `environmentId`. */
    pushPeer: (environmentId: string, snapshot: OrchestrationShellSnapshot) =>
      onPeers.get(environmentId)?.(snapshot),
    pushThread: (thread: Row) => onThreads.get(thread.id)?.(thread),
    onTerminals,
    pushTerminals: (event: unknown) => {
      for (const onEvent of onTerminals) onEvent(event);
    },
    connected: () => onPhase?.("connected" as TuiConnectionPhase),
  };
}

const member = (id: string, label: string, connected: boolean, off = false): ClusterMember => ({
  id,
  label,
  addresses: [],
  connected,
  ...(off ? { off } : {}),
});

const cluster = (members: ReadonlyArray<ReturnType<typeof member>>): ClusterStatus => ({
  clustered: true,
  id: "env-laptop",
  label: "laptop",
  mc: "laptop@host",
  addresses: [],
  members,
});

/** A laptop whose cluster also has a connected desktop and an offline server. */
async function clustered() {
  let status = cluster([
    member("env-desktop", "desktop", true),
    member("env-server", "server", false),
  ]);
  const laptop = machine("laptop", () => status);
  const desktop = machine("desktop");
  const connected: string[] = [];
  const client = makeClusterClient(laptop.client, (environmentId) => {
    connected.push(environmentId);
    return desktop.client;
  });
  const shells: OrchestrationShellSnapshot[] = [];
  client.subscribeShell((snapshot) => shells.push(snapshot));
  await client.clusterStatus();
  // Connecting asked the member what its MC keeps; a test reads what comes after.
  expect(desktop.calls.splice(0)).toEqual(["getServerConfig"]);
  return {
    laptop,
    desktop,
    client,
    connected,
    last: () => shells.at(-1)!,
    setStatus: (next: ClusterStatus) => {
      status = next;
    },
  };
}

const NAMES_ITS_MACHINE = "takes the environment it is for, this machine's when none is named";
const ADDS_HERE = "a project is added on this machine, or through onMachine on another";
const PAIRED_MC = "is about the MC this client is paired with, not a thread or project";

/**
 * What the merged client leaves to this machine's MC on purpose, each with why. A method that is
 * about a thread, a project or a path belongs in `makeClusterClient` instead.
 */
const HOME_ON_PURPOSE: Partial<Record<keyof TuiClient, string>> = {
  hostPlatform: "is the machine this client runs on",
  uploadToMc: "goes to the address an MC signed",
  subscribeSpacePresence: "is asked of the client `machineOf` finds for the page",
  mcCall: NAMES_ITS_MACHINE,
  mcRead: NAMES_ITS_MACHINE,
  subscribeScheduledTasks: NAMES_ITS_MACHINE,
  subscribeMcStream: NAMES_ITS_MACHINE,
  subscribeStoreSpace: NAMES_ITS_MACHINE,
  readCapabilities: NAMES_ITS_MACHINE,
  subscribePlugins: NAMES_ITS_MACHINE,
  subscribePluginTopic: NAMES_ITS_MACHINE,
  lookupRepository: ADDS_HERE,
  cloneRepository: ADDS_HERE,
  createProject: ADDS_HERE,
  createNewProject: ADDS_HERE,
  listTemplates: ADDS_HERE,
  createAppFromTemplate: ADDS_HERE,
  subscribeConnection: PAIRED_MC,
  retryNow: PAIRED_MC,
  subscribeCluster: PAIRED_MC,
  subscribePeerShell: PAIRED_MC,
  clusterInvite: PAIRED_MC,
  clusterUpdate: PAIRED_MC,
  readSettings: PAIRED_MC,
  writeSettings: PAIRED_MC,
  updateSettings: PAIRED_MC,
  listModels: PAIRED_MC,
  refreshProviders: PAIRED_MC,
  updateProvider: PAIRED_MC,
  getSessionScopes: PAIRED_MC,
  subscribeServerSettings: PAIRED_MC,
  subscribeKeybindings: PAIRED_MC,
  subscribeEnvironmentThemes: PAIRED_MC,
  subscribeUsageLimits: PAIRED_MC,
  subscribeConfig: NAMES_ITS_MACHINE,
  subscribeProviders: PAIRED_MC,
  subscribeProviderAuth: PAIRED_MC,
  subscribeProviderInstall: PAIRED_MC,
  subscribeAuthAccess: PAIRED_MC,
  subscribeOpenShellOperation: PAIRED_MC,
  subscribeResourceTelemetry: PAIRED_MC,
  subscribeAws: PAIRED_MC,
};

const rows = (snapshot: OrchestrationShellSnapshot) =>
  snapshot.threads.map((thread) => `${thread.id}@${thread.machine}`);

describe("makeClusterClient", () => {
  it("Given a machine on its own, when its shell arrives, then it is passed through untouched", async () => {
    const laptop = machine("laptop", () => ({ clustered: false, reason: "not started" }));
    const client = makeClusterClient(laptop.client, () => {
      throw new Error("no member to connect to");
    });
    const shells: OrchestrationShellSnapshot[] = [];
    client.subscribeShell((snapshot) => shells.push(snapshot));
    laptop.connected();
    await client.clusterStatus();

    const alone = shell([{ id: "p1" }], [{ id: "t1" }]);
    laptop.pushShell(alone);

    expect(shells.at(-1)).toBe(alone);
  });

  it("Given a server without a cluster, when it connects, then the shell still passes through", async () => {
    const laptop = machine("laptop");
    const client = makeClusterClient(laptop.client, () => laptop.client);
    const shells: OrchestrationShellSnapshot[] = [];
    client.subscribeShell((snapshot) => shells.push(snapshot));
    laptop.connected();
    await Promise.resolve();

    const alone = shell([], [{ id: "t1" }]);
    laptop.pushShell(alone);

    expect(shells.at(-1)).toBe(alone);
  });

  it("Given a member whose settings hide tags, when it says so, then the list names them", async () => {
    const { laptop, desktop, last } = await clustered();
    laptop.pushShell(shell([{ id: "p1" }], [{ id: "t1" }]));
    const said = () => last().machines?.find(({ id }) => id === "env-desktop")?.hiddenTags;
    expect(said()).toBeUndefined();
    desktop.pushSettings({ hiddenThreadTags: ["demo"], hideTaggedThreads: true });
    expect(said()).toEqual(["demo"]);
    desktop.pushSettings({ hiddenThreadTags: ["demo"], hideTaggedThreads: false });
    expect(said()).toBeNull();
  });

  it("Given a subagent on another machine, when it asks for an approval, then its parent says so until it is answered", async () => {
    const { laptop, desktop, last } = await clustered();
    const row = { archivedAt: null, hasPendingApprovals: false, hasPendingUserInput: false };
    const lineage = {
      rootThreadId: "alpha",
      parentThreadId: "alpha",
      relationshipToParent: "subagent",
    };
    const child = { ...row, id: "beta", lineage, session: { status: "running" } };
    const parent = () => withWhatIsAsked(last().threads).find((thread) => thread.id === "alpha");

    laptop.pushShell(shell([], [{ ...row, id: "alpha" }]));
    desktop.pushShell(shell([], [{ ...child, hasPendingApprovals: true }]));
    expect(parent()).toMatchObject({
      hasPendingApprovals: true,
      childRequest: { threadId: "beta", kind: "approval" },
    });

    desktop.pushShell(shell([], [child]));
    expect(parent()).toMatchObject({ hasPendingApprovals: false });
    expect(parent()).not.toHaveProperty("childRequest");
  });

  it("Given a cluster, when each machine's shell arrives, then the rows name their machine", async () => {
    const { laptop, desktop, last, connected } = await clustered();

    laptop.pushShell(shell([{ id: "p-laptop" }], [{ id: "alpha" }]));
    desktop.pushShell(shell([{ id: "p-desktop" }], [{ id: "beta" }]));

    // The offline server gets no client; it is still a machine of the cluster.
    expect(connected).toEqual(["env-desktop"]);
    expect(rows(last())).toEqual(["alpha@laptop", "beta@desktop"]);
    expect(
      last().projects.map((project) => `${project.id}@${project.machine}@${project.machineId}`),
    ).toEqual(["p-laptop@laptop@env-laptop", "env-desktop:p-desktop@desktop@env-desktop"]);
    expect(last().machines).toEqual([
      { id: "env-laptop", label: "laptop", online: true },
      { id: "env-desktop", label: "desktop", online: true },
      { id: "env-server", label: "server", online: false },
    ]);
  });

  it("Given a member the user switched off, then its machine says so until it is back on", async () => {
    const { laptop, client, last, setStatus } = await clustered();
    laptop.pushShell(shell([], []));
    const server = (off: boolean) => member("env-server", "server", false, off);
    setStatus(cluster([member("env-desktop", "desktop", true), server(true)]));
    await client.clusterStatus();
    expect(last().machines?.map((entry) => entry.off)).toEqual([undefined, undefined, true]);
    setStatus(cluster([member("env-desktop", "desktop", true), server(false)]));
    await client.clusterStatus();
    expect(last().machines?.map((entry) => entry.off)).toEqual([undefined, undefined, undefined]);
  });

  describe("switching a machine off", () => {
    const desk = (off: boolean, connected = !off) =>
      cluster([
        { ...member("env-desktop", "desktop", connected), off },
        member("env-server", "server", false),
      ]);
    const lists = async () => {
      const made = await clustered();
      made.setStatus(desk(false));
      await made.client.clusterStatus();
      made.laptop.pushShell(shell([{ id: "p1" }], [{ id: "alpha" }]));
      made.desktop.pushShell(shell([{ id: "p1" }], [{ id: "beta" }]));
      expect(rows(made.last())).toEqual(["alpha@laptop", "beta@desktop"]);
      made.connected.length = 0;
      return made;
    };

    it("takes its rows away and leaves it alone, until it is switched back on", async () => {
      const { laptop, desktop, client, last, connected, setStatus } = await lists();
      setStatus(desk(true));
      await client.clusterSwitch("env-desktop", false);
      expect(laptop.calls).toEqual(["clusterSwitch env-desktop false"]);
      expect(desktop.calls).toEqual(["dispose"]);
      expect(rows(last())).toEqual(["alpha@laptop"]);
      expect(last().projects.map(({ id }) => String(id))).toEqual(["p1"]);
      // Whatever its MC says of it, the user's choice stands.
      setStatus(desk(true, true));
      await client.clusterStatus();
      expect(connected).toEqual([]);
      expect(last().machines?.[1]).toEqual({
        id: "env-desktop",
        label: "desktop",
        online: true,
        off: true,
      });

      setStatus(desk(false));
      await client.clusterSwitch("env-desktop", true);
      expect(connected).toEqual(["env-desktop"]);
      desktop.pushShell(shell([{ id: "p1" }], [{ id: "beta" }]));
      expect(rows(last())).toEqual(["alpha@laptop", "beta@desktop"]);
    });

    it("refuses what is asked of it with why, and searches the others without naming it", async () => {
      const { client, setStatus } = await lists();
      setStatus(desk(true));
      await client.clusterSwitch("env-desktop", false);
      await expect(
        client.updateProject("env-desktop:p1" as never, { title: "New" } as never),
      ).rejects.toThrow("desktop is switched off.");
      expect((await client.searchMessages("cart")).unasked).toEqual(["server"]);
    });

    // Reads the client had out when the user switched it off, answered in every order.
    it.each([
      ["before", "after"],
      ["after", "before"],
      ["after", "after"],
    ])(
      "stays off when a read asked earlier answers %s it and another %s it",
      async (...answered) => {
        const { laptop, client, last, connected, setStatus } = await lists();
        const out = answered.map(() => Promise.withResolvers<ClusterStatus>());
        const reads = out.map(({ promise }) => {
          Object.assign(laptop.client, { clusterStatus: () => promise });
          return client.clusterStatus();
        });
        const answer = async (when: string) => {
          for (const [at, moment] of answered.entries()) {
            if (moment !== when) continue;
            out[at]!.resolve(desk(false));
            await reads[at];
          }
        };
        await answer("before");
        setStatus(desk(true));
        await client.clusterSwitch("env-desktop", false);
        await answer("after");
        expect(connected).toEqual([]);
        expect(rows(last())).toEqual(["alpha@laptop"]);
        expect(last().machines?.[1]?.off).toBe(true);
      },
    );
  });

  it("Given a member whose MC learns to keep project pins and start fresh sessions, when it comes back, then its machine says so", async () => {
    const { laptop, desktop, client, last, setStatus } = await clustered();
    const offline = member("env-server", "server", false);
    laptop.pushShell(shell([], []));
    desktop.pushShell(shell([], []));
    const said = () => last().machines?.map((entry) => entry.projectOrganization);
    expect(said()).toEqual([undefined, undefined, undefined]);

    desktop.capabilities.projectOrganization = true;
    desktop.capabilities.threadFreshSessions = true;
    await client.clusterStatus();
    expect(desktop.calls).toEqual([]);
    setStatus(cluster([member("env-desktop", "desktop", false), offline]));
    await client.clusterStatus();
    setStatus(cluster([member("env-desktop", "desktop", true), offline]));
    await client.clusterStatus();

    expect(desktop.calls).toEqual(["getServerConfig"]);
    expect(said()).toEqual([undefined, true, undefined]);
    expect(last().machines?.map((entry) => entry.freshSessions)).toEqual([
      undefined,
      true,
      undefined,
    ]);
  });

  it("Given a thread on its way to another machine, when only the one it is leaving lists it, then it is shown there as moving", async () => {
    const { laptop, desktop, client, last } = await clustered();
    const moving = { label: "laptop", environmentId: "env-laptop" };

    laptop.pushShell(shell([], []));
    desktop.pushShell(shell([], [{ id: "alpha", moving }]));

    expect(rows(last())).toEqual(["alpha@desktop"]);
    expect(last().threads[0]!.moving).toEqual(moving);
    await client.interrupt("alpha" as Parameters<TuiClient["interrupt"]>[0]);
    expect(desktop.calls).toEqual(["interrupt alpha"]);
  });

  it.each([
    ["the one it is going to answers first", true],
    ["the one it is leaving answers first", false],
  ])(
    "Given a thread the machine it is going to already holds, when the one it is leaving has not let go and %s, then it lives where it went",
    async (_order, destinationFirst) => {
      const { laptop, desktop, client, last } = await clustered();
      const moving = { label: "laptop", environmentId: "env-laptop" };
      const arrive = () => laptop.pushShell(shell([], [{ id: "alpha" }]));
      const leave = () => desktop.pushShell(shell([], [{ id: "alpha", moving }]));

      for (const push of destinationFirst ? [arrive, leave] : [leave, arrive]) push();

      expect(rows(last())).toEqual(["alpha@laptop"]);
      expect(last().threads[0]!.moving).toBeUndefined();
      await client.interrupt("alpha" as Parameters<TuiClient["interrupt"]>[0]);
      expect(laptop.calls).toEqual(["interrupt alpha"]);
      expect(desktop.calls).toEqual([]);
    },
  );

  it("Given a thread that moved, when the machine it left keeps a forwarding row, then it is listed on the machine it moved to", async () => {
    const { laptop, desktop, last } = await clustered();
    const movedTo = { label: "desktop", environmentId: "env-desktop" };

    laptop.pushShell(shell([], [{ id: "alpha", movedTo }]));
    desktop.pushShell(shell([], [{ id: "alpha" }]));

    expect(rows(last())).toEqual(["alpha@desktop"]);
    expect(last().movedAway).toEqual([]);
  });

  it("Given a thread that moved to a machine with no client here, then it is not listed but where it went is kept", async () => {
    const { laptop, desktop, last } = await clustered();
    // The cluster has renamed the machine since: it is named as the cluster names it now.
    const movedTo = { label: "old-server", environmentId: "env-server" };

    laptop.pushShell(shell([], [{ id: "alpha", movedTo }, { id: "beta" }]));
    desktop.pushShell(shell([], []));

    expect(rows(last())).toEqual(["beta@laptop"]);
    expect<unknown>(last().movedAway).toEqual([
      { id: "alpha", movedTo: { label: "server", environmentId: "env-server" } },
    ]);
  });

  it("Given a thread that moved on again, then where it went last is kept", async () => {
    const { laptop, desktop, last } = await clustered();

    laptop.pushShell(
      shell([], [{ id: "alpha", movedTo: { label: "desktop", environmentId: "env-desktop" } }]),
    );
    desktop.pushShell(
      shell([], [{ id: "alpha", movedTo: { label: "server", environmentId: "env-server" } }]),
    );

    expect(rows(last())).toEqual([]);
    expect<unknown>(last().movedAway).toEqual([
      { id: "alpha", movedTo: { label: "server", environmentId: "env-server" } },
    ]);
  });

  it("Given a thread that moved and was deleted where it went, then nothing says it lives on", async () => {
    const { laptop, desktop, last } = await clustered();

    laptop.pushShell(
      shell([], [{ id: "alpha", movedTo: { label: "desktop", environmentId: "env-desktop" } }]),
    );
    desktop.pushShell(shell([], []));

    expect(rows(last())).toEqual([]);
    expect(last().movedAway).toEqual([]);
  });

  it("Given a thread that moved to a machine still loading its list, then where it went is kept and the machine is online", async () => {
    const { laptop, last } = await clustered();

    laptop.pushShell(
      shell([], [{ id: "alpha", movedTo: { label: "desktop", environmentId: "env-desktop" } }]),
    );

    // The desktop is connected but has sent no list yet: a link says it is loading (conversation.ts).
    expect<unknown>(last().movedAway).toEqual([
      { id: "alpha", movedTo: { label: "desktop", environmentId: "env-desktop" } },
    ]);
    expect(last().machines?.find(({ id }) => id === "env-desktop")?.online).toBe(true);
  });

  it("Given a machine on its own that a thread left, then the thread is not listed but where it went is kept", async () => {
    const laptop = machine("laptop", () => cluster([]));
    const client = makeClusterClient(laptop.client, () => {
      throw new Error("no member to connect to");
    });
    const shells: OrchestrationShellSnapshot[] = [];
    client.subscribeShell((snapshot) => shells.push(snapshot));
    await client.clusterStatus();

    const movedTo = { label: "desktop", environmentId: "env-desktop" };
    laptop.pushShell(shell([], [{ id: "alpha", movedTo }, { id: "beta" }]));

    expect<unknown>(shells.at(-1)!.threads.map((thread) => thread.id)).toEqual(["beta"]);
    expect<unknown>(shells.at(-1)!.movedAway).toEqual([{ id: "alpha", movedTo }]);
  });

  it("Given threads on two machines, when one is acted on, then its own machine is asked", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([], [{ id: "alpha" }]));
    desktop.pushShell(shell([], [{ id: "beta" }]));

    await client.interrupt("beta" as Parameters<TuiClient["interrupt"]>[0]);
    await client.interrupt("alpha" as Parameters<TuiClient["interrupt"]>[0]);
    await client.searchThread({ threadId: "beta", query: "cart" } as Parameters<
      TuiClient["searchThread"]
    >[0]);

    expect(desktop.calls).toEqual(["interrupt beta", "searchThread beta cart"]);
    expect(laptop.calls).toEqual(["interrupt alpha"]);
  });

  it("Given a cluster with a machine out of reach, when messages are searched, then the others answer and it is named", async () => {
    const { laptop, desktop, client } = await clustered();
    const search = async () => {
      const { matches, unasked } = await client.searchMessages("cart");
      return { found: matches.map(({ threadId }) => threadId), unasked };
    };
    expect(await search()).toEqual({ found: ["on-laptop", "on-desktop"], unasked: ["server"] });

    desktop.local.answers = Promise.reject(new Error("no answer"));
    expect(await search()).toEqual({ found: ["on-laptop"], unasked: ["desktop", "server"] });

    laptop.local.answers = Promise.reject(new Error("no answer here"));
    await expect(client.searchMessages("cart")).rejects.toThrow("no answer here");
  });

  it("Given two machines that left settled threads out, when they are read, then each reads its own", async () => {
    const { laptop, desktop, client, last } = await clustered();
    type Ask = Parameters<TuiClient["readSettledThreads"]>[0];
    const leaving = (count: number) => {
      const settledLeftOut = count > 0 ? [{ projectId: "p1", plugin: false, count }] : [];
      return Object.assign(shell([{ id: "p1" }], []), { settledLeftOut });
    };
    laptop.pushShell(leaving(3));
    desktop.pushShell(leaving(4));
    expect(last().settledLeftOut as unknown).toEqual([
      { projectId: "p1", plugin: false, count: 3 },
      { projectId: "env-desktop:p1", plugin: false, count: 4 },
    ]);

    const page = { plugin: false, limit: 25 };
    await client.readSettledThreads({ projectIds: ["env-desktop:p1"], ...page });
    expect(laptop.calls).toEqual([]);
    expect(desktop.calls).toEqual([
      `readSettled ${JSON.stringify({ projectIds: ["p1"], ...page })}`,
    ]);

    // A machine that holds all of its threads has nothing to look for.
    laptop.pushShell(leaving(0));
    const search: Ask = { query: "bill" };
    await client.readSettledThreads(search);
    expect(laptop.calls).toEqual([]);
    expect(desktop.calls).toHaveLength(2);

    // One that fails says so, once the others have answered.
    laptop.pushShell(leaving(3));
    laptop.local.answers = Promise.reject(new Error("no answer"));
    await expect(client.readSettledThreads(search)).rejects.toThrow("no answer");
    expect(desktop.calls).toHaveLength(3);
  });

  it("Given a link to a thread no machine lists yet, when it is found on the one the link names, then that machine is asked from then on", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([], []));
    desktop.pushShell(shell([], []));
    const made = "made" as Parameters<TuiClient["interrupt"]>[0];

    expect(await client.findThread(made, "env-desktop")).toBe("open");
    await client.interrupt(made);
    expect(desktop.calls).toEqual(["find made", "interrupt made"]);

    // One that names no machine asks this one.
    await client.findThread("other" as typeof made, "");
    expect(laptop.calls).toEqual(["find other"]);
  });

  it("Given a thread on another machine, when a side chat of it starts, then that machine makes it and is asked about it before its list has it", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([], [{ id: "alpha" }]));
    desktop.pushShell(shell([], [{ id: "beta" }]));
    const on = (id: string) => id as Parameters<TuiClient["interrupt"]>[0];
    await client.interrupt(await client.startSideChat(on("beta"), {}));
    expect(desktop.calls).toEqual(["startSideChat beta", "interrupt side-of-beta"]);
    await client.interrupt(await client.startSideChat(on("alpha"), {}));
    expect(laptop.calls).toEqual(["startSideChat alpha", "interrupt side-of-alpha"]);
  });

  it("Given a link's thread is looked for on another machine, when the caller stops looking, then that machine is told", async () => {
    const { desktop, client } = await clustered();
    const made = "made" as Parameters<TuiClient["interrupt"]>[0];
    const stopped = AbortSignal.abort(new Error("stopped looking"));
    const looking = client.findThread(made, "env-desktop", stopped);
    await expect(looking).rejects.toThrow("stopped looking");
    expect(desktop.calls).toEqual(["find made"]);
  });

  it("Given a thread on another machine, when a file it shows is saved, then that machine writes it", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([{ id: "p-laptop", workspaceRoot: "/src/site" }], [{ id: "alpha" }]));
    desktop.pushShell(shell([{ id: "p-desktop", workspaceRoot: "/src/shop" }], [{ id: "beta" }]));

    await client.writeFile("/src/shop", "src/cart.ts", "cart");
    // One the agent left outside the project goes by its full path, to the same machine.
    await client.writeFile("/src/shop", "/tmp/report/menu.csv", "menu");

    expect(desktop.calls).toEqual([
      "writeFile /src/shop src/cart.ts",
      "writeFile /src/shop /tmp/report/menu.csv",
    ]);
    expect(laptop.calls).toEqual([]);
  });

  it("Given a project on another machine, when a pull request is checked out for it, then that machine does it", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/site" }], []));
    desktop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], []));

    await client.preparePullRequest({ cwd: "/src/shop", reference: "#42", mode: "worktree" }, null);

    expect(desktop.calls).toEqual(["preparePullRequest /src/shop #42"]);
    expect(laptop.calls).toEqual([]);
  });

  it("Given two machines with a project at the same path, when a pull request is checked out for a thread of one, then a draft in the other's does not take it", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], []));
    desktop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], []));
    client.viewProject("p1");

    await client.preparePullRequest(
      { cwd: "/src/shop", reference: "#42", mode: "worktree" },
      "env-desktop:p1",
    );

    expect(desktop.calls).toEqual(["preparePullRequest /src/shop #42"]);
    expect(laptop.calls).toEqual([]);
  });

  it("Given projects still being cloned, when their machines tell how far they are, then each is named as in the list", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/site" }], []));
    desktop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], []));

    const told: string[] = [];
    for (const cwd of ["/src/site", "/src/shop"])
      client.subscribeProjectClones(cwd, (clones) =>
        told.push(...clones.map((clone) => clone.projectId)),
      );

    expect(told).toEqual(["p1", "env-desktop:p1"]);
  });

  it("Given an open thread, when it moves to another machine, then it is followed there", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([], [{ id: "alpha" }]));
    desktop.pushShell(shell([], []));
    const stop = client.subscribeThread(
      "alpha" as Parameters<TuiClient["subscribeThread"]>[0],
      () => {},
    );
    expect([...laptop.threadSubs]).toEqual(["alpha"]);

    desktop.pushShell(shell([], [{ id: "alpha" }]));
    laptop.pushShell(
      shell([], [{ id: "alpha", movedTo: { label: "desktop", environmentId: "env-desktop" } }]),
    );

    expect([...laptop.threadSubs]).toEqual([]);
    expect([...desktop.threadSubs]).toEqual(["alpha"]);

    stop();
    expect([...desktop.threadSubs]).toEqual([]);
  });

  it("Given the same checkout path on two machines, when it is read, then the open thread's machine is asked", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([{ id: "p-laptop", workspaceRoot: "/src/shop" }], [{ id: "alpha" }]));
    desktop.pushShell(
      shell(
        [
          { id: "p-desktop", workspaceRoot: "/src/shop" },
          { id: "p-docs", workspaceRoot: "/src/docs" },
        ],
        [{ id: "beta" }],
      ),
    );

    // A path only one machine has names that machine.
    await client.listRefs("/src/docs");
    expect(desktop.calls).toEqual(["listRefs /src/docs"]);

    client.subscribeThread("beta" as Parameters<TuiClient["subscribeThread"]>[0], () => {});
    await client.listRefs("/src/shop");
    expect(desktop.calls).toEqual(["listRefs /src/docs", "listRefs /src/shop"]);
    expect(laptop.calls).toEqual([]);

    // A thread read beside it leaves the open one on screen.
    const read = client.subscribeThread(
      "alpha" as Parameters<TuiClient["subscribeThread"]>[0],
      () => {},
      { beside: true },
    );
    await client.listRefs("/src/shop");
    expect(laptop.calls).toEqual([]);
    read();

    // A draft opened in the laptop's project over that thread means the laptop's checkout.
    client.viewProject("p-laptop");
    await client.listRefs("/src/shop");
    expect(laptop.calls).toEqual(["listRefs /src/shop"]);
    // Closed again, the path is the open thread's machine's once more.
    client.viewProject(null);
    await client.listRefs("/src/shop");
    expect(desktop.calls).toEqual([
      "listRefs /src/docs",
      "listRefs /src/shop",
      "listRefs /src/shop",
      "listRefs /src/shop",
    ]);
    expect(laptop.calls).toEqual(["listRefs /src/shop"]);
  });

  it("Given an attachment of one name on two machines, when it is read, then its own thread's machine is asked", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([{ id: "p-laptop", workspaceRoot: "/src/site" }], [{ id: "alpha" }]));
    desktop.pushShell(shell([{ id: "p-desktop", workspaceRoot: "/src/shop" }], [{ id: "beta" }]));
    const file = { fileName: "notes.md", mimeType: "text/plain" };

    client.subscribeThread("beta" as Parameters<TuiClient["subscribeThread"]>[0], () => {});
    expect(await client.getAttachmentUrl("notes", file)).toBe("https://desktop/notes?notes.md");
    client.subscribeThread("alpha" as Parameters<TuiClient["subscribeThread"]>[0], () => {});
    expect(await client.getAttachmentUrl("notes", file)).toBe("https://laptop/notes?notes.md");
    // One copied from the other thread is still that thread's.
    expect(await client.getAttachmentUrl("notes", undefined, "beta")).toBe("https://desktop/notes");
  });

  describe("localPathFor", () => {
    const withShop = async () => {
      const setup = await clustered();
      setup.laptop.pushShell(shell([{ id: "p-docs", workspaceRoot: "/src/docs" }], []));
      setup.desktop.pushShell(shell([{ id: "p-shop", workspaceRoot: "/home/sam/shop" }], []));
      return setup;
    };

    it("Given a checkout of this machine's MC, when it is opened, then the path is its own", async () => {
      const { laptop, desktop, client } = await withShop();

      expect(await client.localPathFor("/src/docs")).toEqual({ path: "/src/docs" });
      expect(laptop.calls).toEqual(["localPathFor /src/docs"]);
      expect(desktop.calls).toEqual([]);
    });

    it("Given a member on another machine, when its checkout is opened, then this machine's MC names the folder it keeps for it", async () => {
      const { laptop, desktop, client } = await withShop();
      desktop.local.here = false;

      expect(await client.localPathFor("/home/sam/shop")).toEqual({
        path: "/machines/env-desktop/home/sam/shop",
      });
      expect(laptop.calls).toEqual(["localPathFor /home/sam/shop env-desktop"]);
    });

    it("Given a member on another machine and a client that is not on the MC's machine, when its checkout is opened, then the client is told why not", async () => {
      const { laptop, desktop, client } = await withShop();
      desktop.local.here = false;
      laptop.local.here = false;

      expect(await client.localPathFor("/home/sam/shop")).toEqual({ problem: "elsewhere" });
    });

    it("Given a member on this machine, when its checkout is opened, then its own path is used and it starts the editor", async () => {
      const { laptop, desktop, client } = await withShop();

      expect(await client.localPathFor("/home/sam/shop")).toEqual({
        path: "/home/sam/shop",
        environmentId: "env-desktop",
      });
      expect(desktop.calls).toEqual(["localPathFor /home/sam/shop"]);
      expect(laptop.calls).toEqual([]);

      // The editors it offers are its own, from the config its socket brought.
      await client.getServerConfig("/home/sam/shop");
      expect(desktop.calls).toEqual(["localPathFor /home/sam/shop", "getServerConfig"]);
      await client.getServerConfig();
      expect(laptop.calls).toEqual(["getServerConfig"]);
    });

    it("Given a member on this machine and a client whose own MC is on another machine, when its checkout is opened, then the member still starts the editor", async () => {
      const { laptop, client } = await withShop();
      laptop.local.here = false;

      expect(await client.localPathFor("/home/sam/shop")).toEqual({
        path: "/home/sam/shop",
        environmentId: "env-desktop",
      });
    });
  });

  it("Given two machines that use the same project id, when their shells arrive, then each machine's project stays its own", async () => {
    const { laptop, desktop, client, last } = await clustered();
    laptop.pushShell(
      shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "alpha", projectId: "p1" }]),
    );
    desktop.pushShell(
      shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "beta", projectId: "p1" }]),
    );

    expect(last().projects.map((project) => `${project.id}@${project.machine}`)).toEqual([
      "p1@laptop",
      "env-desktop:p1@desktop",
    ]);
    expect(last().threads.map((thread) => `${thread.id} in ${thread.projectId}`)).toEqual([
      "alpha in p1",
      "beta in env-desktop:p1",
    ]);

    // A thread's own detail names its project as the list does.
    const details: string[] = [];
    client.subscribeThread("beta" as Parameters<TuiClient["subscribeThread"]>[0], (thread) =>
      details.push(thread.projectId),
    );
    desktop.pushThread({ id: "beta", projectId: "p1" });
    expect(details).toEqual(["env-desktop:p1"]);

    // Each machine is asked about its own project, by the id it knows it by.
    const [mine, theirs] = last().projects;
    const create = (project: typeof mine) =>
      client.createThread({ projectId: project!.id } as Parameters<TuiClient["createThread"]>[0]);
    await create(theirs);
    await create(mine);
    expect(desktop.calls).toEqual(["createThread p1"]);
    expect(laptop.calls).toEqual(["createThread p1"]);

    client.viewProject(theirs!.id);
    await client.listRefs("/src/shop");
    expect(desktop.calls).toEqual(["createThread p1", "listRefs /src/shop"]);

    // A folder of the same path on both: the project says whose providers and settings to read.
    await client.getServerConfig("/src/shop", theirs!.id);
    expect(desktop.calls.splice(2)).toEqual(["getServerConfig"]);
    await client.getServerConfig("/src/shop", mine!.id);
    expect(laptop.calls.splice(1)).toEqual(["getServerConfig"]);

    // The MC this terminal is paired with places a thread, and a move answers, in the machine's own ids.
    const placed = await client.placeThread({
      environmentId: "env-desktop",
      projectId: theirs!.id,
    });
    expect(laptop.calls.at(-1)).toBe("placeThread env-desktop p1");
    expect(placed).toEqual({ environmentId: "env-desktop", projectId: "env-desktop:p1" });
    const moved = await client.moveThread({ threadId: "alpha", machine: "env-desktop" });
    expect(moved).toMatchObject({ status: "moved", projectId: "env-desktop:p1" });
  });

  describe("a project on another machine", () => {
    type Ref = Parameters<TuiClient["pullRequestDetail"]>[0];
    const THEIRS = "env-desktop:p1" as Ref["projectId"];
    const ref = (projectId: string) => ({ projectId, number: 42 }) as Ref;

    /** Both machines call their project `p1`, each at a path of its own. */
    const withProjects = async () => {
      const setup = await clustered();
      setup.laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/site" }], [{ id: "alpha" }]));
      setup.desktop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "beta" }]));
      return setup;
    };

    it("Given two machines with the same project id, when one's is renamed, then only that machine renames it", async () => {
      const { laptop, desktop, client } = await withProjects();

      await client.updateProject(THEIRS, { title: "Shop" });

      expect(desktop.calls).toEqual(["updateProject p1 Shop"]);
      expect(laptop.calls).toEqual([]);
    });

    it("Given two machines with the same project id, when one's is removed, then only that machine removes it", async () => {
      const { laptop, desktop, client } = await withProjects();

      await client.deleteProject(THEIRS);

      expect(desktop.calls).toEqual(["deleteProject p1"]);
      expect(laptop.calls).toEqual([]);
    });

    it("Given its pull requests, when they are listed, read and acted on, then its machine is asked and the answers name the project as the list does", async () => {
      const { laptop, desktop, client } = await withProjects();

      const listing = await client.listPullRequests(THEIRS);
      expect<unknown>(listing.entries.map((entry) => entry.projectId)).toEqual([THEIRS]);
      expect<unknown>(listing.errors.map((entry) => entry.projectId)).toEqual([THEIRS]);
      expect((await client.pullRequestDetail(ref(THEIRS))).projectId).toBe(THEIRS);
      await client.runPullRequestAction({ ...ref(THEIRS), action: "close" } as never);

      expect(desktop.calls).toEqual([
        "listPullRequests p1",
        "pullRequestDetail p1 42",
        "runPullRequestAction p1 close",
      ]);
      expect(laptop.calls).toEqual([]);

      // This machine's own go by their own id, both ways.
      expect((await client.pullRequestDetail(ref("p1"))).projectId as string).toBe("p1");
      expect(laptop.calls).toEqual(["pullRequestDetail p1 42"]);
    });

    it("Given a pull request with the same number on both machines, when it is searched for, watched and gone on with, then only its own machine is asked", async () => {
      const { laptop, desktop, client } = await withProjects();
      const link = { host: "github.com", repository: "acme/shop", number: 42, url: "" };
      const beta = "beta" as Parameters<TuiClient["linkPullRequest"]>[0];

      await client.listPullRequests(THEIRS, { state: "all", query: "tax" });
      const { threads } = await client.linkedThreads(ref(THEIRS));
      expect(threads.map((thread) => thread.projectId as string)).toEqual([THEIRS]);
      await client.linkPullRequest(beta, link);
      await client.watchPullRequest(beta, link, false);
      await client.unlinkPullRequest(beta, link);

      expect(desktop.calls).toEqual([
        "listPullRequests p1 all tax",
        "linkedThreads p1 42",
        "linkPullRequest beta 42",
        "watchPullRequest beta 42 false",
        "unlinkPullRequest beta 42",
      ]);
      expect(laptop.calls).toEqual([]);
    });

    it("Given its checkout is in the same folder as this machine's, when its worktrees are listed, followed, made and removed, then its machine does it", async () => {
      const { laptop, desktop, client } = await clustered();
      laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "alpha" }]));
      desktop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "beta" }]));

      await client.listRefs("/src/shop", undefined, THEIRS);
      client.followRefs("/src/shop", () => {}, THEIRS);
      await client.createWorktree("/src/shop", "main", "tax", THEIRS);
      await client.removeWorktree("/src/shop", "/trees/tax", THEIRS);

      expect(desktop.calls).toEqual([
        "listRefs /src/shop",
        "followRefs /src/shop",
        "createWorktree /src/shop main tax",
        "removeWorktree /src/shop /trees/tax",
      ]);
      expect(laptop.calls).toEqual([]);
    });

    it("Given its checkout is in the same folder as this machine's, when its commits are read, then its machine does it", async () => {
      const { laptop, desktop, client } = await clustered();
      laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "alpha" }]));
      desktop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "beta" }]));

      await client.branchCommits("/src/shop", THEIRS);
      await client.commitDiff("/src/shop", "a1b2c3d", false, THEIRS);
      await client.commitLink("/src/shop", "https://x.dev/c/a1b2c3d", THEIRS);

      expect(desktop.calls).toEqual([
        "branchCommits /src/shop",
        "commitDiff /src/shop a1b2c3d",
        "commitLink /src/shop https://x.dev/c/a1b2c3d",
      ]);
      expect(laptop.calls).toEqual([]);
    });

    it("Given its threads and checkouts, when one is snoozed, given a terminal, published or committed, then its machine does it", async () => {
      const { laptop, desktop, client } = await withProjects();
      const beta = "beta" as Parameters<TuiClient["interrupt"]>[0];

      await client.snoozeThread(beta, "2026-12-27T09:00:00.000Z");
      await client.terminalOpen({ threadId: beta, terminalId: "t", cwd: "/src/shop" } as never);
      await client.publishRepository({ cwd: "/src/shop" } as never, THEIRS);
      await client.discoverSourceControl({ cwd: "/src/shop", projectId: THEIRS });
      const phases: unknown[] = [];
      await client.runGitStackedAction({ cwd: "/src/shop", action: "commit" }, (event) =>
        phases.push(event),
      );

      expect(desktop.calls).toEqual([
        "snoozeThread beta 2026-12-27T09:00:00.000Z",
        "terminalOpen beta",
        "publishRepository /src/shop",
        "discoverSourceControl",
        "runGitStackedAction /src/shop",
      ]);
      expect(phases).toEqual(["desktop commits"]);
      expect(laptop.calls).toEqual([]);

      // Adding a project looks at this machine's tools, whatever is on screen.
      client.viewProject(THEIRS);
      await client.discoverSourceControl();
      expect(laptop.calls).toEqual(["discoverSourceControl"]);
    });

    it("Given its machine leaves while its pull requests are read, when the answers come, then they still name the project as its machine's", async () => {
      const { desktop, client, setStatus } = await withProjects();

      const answers = Promise.withResolvers<void>();
      desktop.local.answers = answers.promise;
      const listing = client.listPullRequests(THEIRS);
      const detail = client.pullRequestDetail(ref(THEIRS));
      setStatus(cluster([]));
      await client.clusterStatus();
      answers.resolve();

      expect<unknown>((await listing).entries.map((entry) => entry.projectId)).toEqual([THEIRS]);
      expect((await detail).projectId).toBe(THEIRS);
      expect(desktop.calls).toEqual(["listPullRequests p1", "pullRequestDetail p1 42", "dispose"]);
    });

    it("Given both machines have a checkout at one path, when one's is published, then its own machine is asked, also after it left", async () => {
      const { laptop, desktop, client, setStatus } = await withProjects();
      laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "alpha" }]));
      const checkout = { cwd: "/src/shop", projectId: THEIRS };

      await client.discoverSourceControl(checkout);
      await client.publishRepository({ cwd: checkout.cwd } as never, THEIRS);
      expect(desktop.calls).toEqual(["discoverSourceControl", "publishRepository /src/shop"]);

      setStatus(cluster([]));
      await client.clusterStatus();
      const reason = "This project's MC cannot be reached: desktop has left the cluster.";
      await expect(
        client.publishRepository({ cwd: checkout.cwd } as never, THEIRS),
      ).rejects.toThrow(reason);
      expect(laptop.calls).toEqual([]);
    });

    it("Given both machines have a checkout at one path, when git works in one's, then its own machine does it, whatever is on screen and also after it left", async () => {
      const { laptop, desktop, client, setStatus } = await withProjects();
      laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], [{ id: "alpha" }]));
      const cwd = "/src/shop";
      const git = (projectId: string) => {
        const of = projectId as Ref["projectId"];
        client.subscribeVcsStatus(cwd, () => {}, of)();
        return [
          client.runGitStackedAction({ cwd, action: "push" }, undefined, of),
          client.runGitPull(cwd, of),
          client.refreshVcsStatus(cwd, of),
        ];
      };
      const asked = ["subscribeVcsStatus", "runGitStackedAction", "runGitPull", "refreshVcsStatus"];
      const calls = asked.map((method) => `${method} ${cwd}`);

      client.viewProject("p1");
      await Promise.all(git(THEIRS));
      expect([desktop.calls.splice(0), laptop.calls]).toEqual([calls, []]);
      client.viewProject(THEIRS);
      await Promise.all(git("p1"));
      expect([desktop.calls, laptop.calls.splice(0)]).toEqual([[], calls]);

      setStatus(cluster([]));
      await client.clusterStatus();
      const reason = "This project's MC cannot be reached: desktop has left the cluster.";
      for (const refused of git(THEIRS)) await expect(refused).rejects.toThrow(reason);
      expect(laptop.calls).toEqual([]);
    });

    it.each([
      ["was never reachable", "env-server", "server is offline."],
      [
        "has left the cluster",
        "env-desktop",
        "This project's MC cannot be reached: desktop has left the cluster.",
      ],
    ])(
      "Given a machine that %s, when its project is asked for, then the call says so and this machine is not asked",
      async (_why, machineId, reason) => {
        const { laptop, desktop, client, setStatus } = await withProjects();
        setStatus(cluster([member("env-server", "server", false)]));
        await client.clusterStatus();
        desktop.calls.length = 0;
        const theirs = `${machineId}:p1` as Ref["projectId"];

        await expect(client.updateProject(theirs, { title: "Shop" })).rejects.toThrow(reason);
        await expect(client.deleteProject(theirs)).rejects.toThrow(reason);
        await expect(client.pullRequestDetail(ref(theirs))).rejects.toThrow(reason);
        await expect(
          client.createThread({ projectId: theirs } as Parameters<TuiClient["createThread"]>[0]),
        ).rejects.toThrow(reason);
        // A checkout of a draft in that project is on that machine too: watching it shows nothing.
        client.viewProject(theirs);
        await expect(client.listRefs("/src/none")).rejects.toThrow(reason);
        client.subscribeVcsStatus("/src/none", () => {})();

        expect(laptop.calls).toEqual([]);
        expect(desktop.calls).toEqual([]);
      },
    );
  });

  it("Given terminals on two machines, when they come and go, then the terminal hears of both", async () => {
    const { laptop, desktop, client, setStatus } = await clustered();
    const terminal = (threadId: string) => ({ threadId, terminalId: "term-1" });
    const told: unknown[] = [];
    const stop = client.subscribeTerminalMetadata((event) => told.push(event));

    laptop.pushTerminals({ type: "snapshot", terminals: [terminal("alpha")] });
    desktop.pushTerminals({ type: "snapshot", terminals: [terminal("beta")] });
    desktop.pushTerminals({ type: "upsert", terminal: terminal("gamma") });
    desktop.pushTerminals({ type: "remove", ...terminal("beta") });
    // A snapshot starts one machine's list over, not the other's.
    laptop.pushTerminals({ type: "snapshot", terminals: [] });

    expect(told).toEqual([
      { type: "snapshot", terminals: [terminal("alpha")] },
      { type: "snapshot", terminals: [terminal("alpha"), terminal("beta")] },
      { type: "upsert", terminal: terminal("gamma") },
      { type: "remove", ...terminal("beta") },
      { type: "snapshot", terminals: [terminal("gamma")] },
    ]);

    // One that leaves the cluster is no longer heard, nor is any once nobody listens.
    setStatus(cluster([]));
    await client.clusterStatus();
    expect(told.at(-1)).toEqual({ type: "snapshot", terminals: [] });
    expect(desktop.onTerminals.size).toBe(0);
    stop();
    expect(laptop.onTerminals.size).toBe(0);
  });

  it("Given an open thread of a member, when that member leaves the cluster and comes back, then the thread says so meanwhile", async () => {
    const { laptop, desktop, client, setStatus } = await clustered();
    laptop.pushShell(shell([], []));
    desktop.pushShell(shell([], [{ id: "beta" }]));
    const told: Array<string | null | undefined> = [];
    client.subscribeThread("beta" as Parameters<TuiClient["subscribeThread"]>[0], (_, page) =>
      told.push(page.unreachable),
    );
    desktop.pushThread({ id: "beta" });

    setStatus(cluster([member("env-desktop", "desktop", false)]));
    await client.clusterStatus();
    desktop.pushThread({ id: "beta" });
    setStatus(cluster([member("env-desktop", "desktop", true)]));
    await client.clusterStatus();

    expect(told).toEqual([
      null,
      "This thread's MC cannot be reached: desktop has left the cluster.",
      "This thread's MC cannot be reached: desktop has left the cluster.",
      null,
    ]);
    expect([...desktop.threadSubs]).toEqual(["beta"]);
  });

  type ThreadId = Parameters<TuiClient["subscribeThread"]>[0];
  const offlineRows = (snapshot: OrchestrationShellSnapshot) =>
    snapshot.threads.map((thread) => `${thread.id}@${thread.machine}${thread.offline ? "!" : ""}`);

  it("Given a member that is offline from the start, when it connects, then its threads are listed all along and only asked for from then on", async () => {
    const { laptop, desktop, client, connected, last, setStatus } = await clustered();
    laptop.pushShell(shell([], [{ id: "alpha" }]));
    desktop.pushShell(shell([], []));
    laptop.pushPeer("env-server", shell([{ id: "p1" }], [{ id: "gamma", projectId: "p1" }]));

    expect(offlineRows(last())).toEqual(["alpha@laptop", "gamma@server!"]);
    expect(last().threads[1]!.projectId).toBe("env-server:p1" as never);
    expect(client.peekThread("gamma" as ThreadId)).toBeNull();
    const until = "2026-12-30T00:00:00.000Z";
    await expect(client.snoozeThread("gamma" as ThreadId, until)).rejects.toThrow(
      "server is offline.",
    );
    expect(laptop.calls.filter((call) => call.startsWith("snooze"))).toEqual([]);

    setStatus(cluster([member("env-server", "server", true)]));
    await client.clusterStatus();
    expect(connected).toEqual(["env-desktop", "env-server"]);
    // Its own list has not come yet: what was heard of it stands, once.
    expect(offlineRows(last())).toEqual(["alpha@laptop", "gamma@server"]);
    await client.snoozeThread("gamma" as ThreadId, until);
    expect(desktop.calls).toContain(`snoozeThread gamma ${until}`);

    // The machine's own list replaces it, and nothing heard later does.
    desktop.pushShell(shell([], [{ id: "delta" }]));
    laptop.pushPeer("env-server", shell([], [{ id: "gamma" }]));
    expect(offlineRows(last())).toEqual(["alpha@laptop", "delta@server"]);
  });

  it("Given a member that goes offline, when its thread is acted on, then it is refused by the machine's name while the thread stays readable", async () => {
    const { laptop, desktop, client, last, setStatus } = await clustered();
    laptop.pushShell(shell([], []));
    desktop.pushShell(shell([], [{ id: "beta" }]));
    const read: string[] = [];
    client.subscribeThread("beta" as ThreadId, (thread) => read.push(thread.id));
    desktop.calls.length = 0;

    setStatus(cluster([member("env-desktop", "desktop", false)]));
    await client.clusterStatus();
    desktop.pushThread({ id: "beta" });

    expect(offlineRows(last())).toEqual(["beta@desktop!"]);
    expect(read).toEqual(["beta"]);
    await expect(client.interrupt("beta" as ThreadId)).rejects.toThrow("desktop is offline.");
    expect([laptop.calls, desktop.calls].flat()).not.toContain("interrupt beta");

    setStatus(cluster([member("env-desktop", "desktop", true)]));
    await client.clusterStatus();
    await client.interrupt("beta" as ThreadId);
    expect(offlineRows(last())).toEqual(["beta@desktop"]);
    expect(desktop.calls).toContain("interrupt beta");
  });

  it("Given a thread that moved off a machine before it was heard of again, when both list it, then the machine in reach has it", async () => {
    const { laptop, desktop, client, last } = await clustered();
    laptop.pushShell(shell([], []));
    laptop.pushPeer("env-server", shell([], [{ id: "beta" }]));
    expect(offlineRows(last())).toEqual(["beta@server!"]);
    desktop.pushShell(shell([], [{ id: "beta" }]));

    expect(offlineRows(last())).toEqual(["beta@desktop"]);
    await client.interrupt("beta" as ThreadId);
    expect(desktop.calls).toContain("interrupt beta");
  });

  it("Given a member that left the cluster, when the cluster is read again, then its rows and its client go", async () => {
    const { laptop, desktop, client, last, setStatus } = await clustered();
    laptop.pushShell(shell([], [{ id: "alpha" }]));
    desktop.pushShell(shell([], [{ id: "beta" }]));

    setStatus(cluster([member("env-server", "server", false)]));
    await client.clusterStatus();

    expect(rows(last())).toEqual(["alpha@laptop"]);
    expect(desktop.calls).toEqual(["dispose"]);
  });

  it("Given a project added on another member, then that machine is asked and its answer is named as the list names it", async () => {
    const { laptop, desktop, client, setStatus } = await clustered();
    laptop.calls.length = 0;
    desktop.calls.length = 0;

    const there = client.onMachine!("env-desktop");
    await there.browseFilesystem("~/");
    expect(await there.createProject("/work/api")).toBe("env-desktop:p-new" as never);
    expect(await there.createNewProject("notes")).toMatchObject({
      projectId: "env-desktop:p-new",
      workspaceRoot: "/projects/notes",
    });
    expect(desktop.calls).toEqual([
      "browseFilesystem ~/",
      "createProject /work/api",
      "createNewProject notes",
    ]);
    expect(laptop.calls).toEqual([]);

    // This machine's own projects go by their own ids.
    expect(await client.onMachine!("env-laptop").createProject("/work/web")).toBe("p-new" as never);
    expect(laptop.calls).toEqual(["createProject /work/web"]);

    // One that left meanwhile refuses, rather than adding the project here.
    setStatus(cluster([]));
    await client.clusterStatus();
    await expect(client.onMachine!("env-desktop").createProject("/work/api")).rejects.toThrow(
      "desktop has left the cluster.",
    );
  });

  it("Given a member that was renamed, when the cluster is read again, then its rows carry the new name", async () => {
    const { laptop, desktop, client, last, setStatus } = await clustered();
    laptop.pushShell(shell([], []));
    desktop.pushShell(shell([{ id: "p-desktop" }], [{ id: "beta" }]));

    setStatus(cluster([member("env-desktop", "workstation", true)]));
    await client.clusterStatus();

    expect(rows(last())).toEqual(["beta@workstation"]);
    expect(last().projects.map((project) => project.machine)).toEqual(["workstation"]);
  });

  it("Given a file for a machine of the cluster, when it is uploaded or discarded, then that machine's MC is asked", async () => {
    const { laptop, desktop, client, setStatus } = await clustered();
    const file = { name: "design.pdf", mimeType: "application/pdf", sizeBytes: 3 };
    const read = () => Promise.resolve(new Uint8Array(3));
    laptop.calls.splice(0);

    expect(await client.uploadFile("env-desktop", file, read)).toBe("pending on desktop");
    await client.discardUpload("env-desktop", "pending-1");
    expect(desktop.calls).toEqual(["uploadFile design.pdf", "discardUpload pending-1"]);
    expect(laptop.calls).toEqual([]);

    expect(await client.uploadFile("env-laptop", file, read)).toBe("pending on laptop");
    expect(await client.uploadFile(null, file, read)).toBe("pending on laptop");
    expect(desktop.calls).toHaveLength(2);

    // A machine that left gets nothing, and this one is not given its file instead.
    setStatus(cluster([]));
    await client.clusterStatus();
    laptop.calls.splice(0);
    await expect(client.uploadFile("env-desktop", file, read)).rejects.toThrow(
      "desktop has left the cluster.",
    );
    expect(laptop.calls).toEqual([]);
  });

  it("Given a thread moving between machines, when the one it leaves lets its terminal go last, then the terminal stays", async () => {
    const { laptop, desktop, client } = await clustered();
    const id = { threadId: "alpha", terminalId: "term-1" };
    const told: unknown[] = [];
    client.subscribeTerminalMetadata((event) => told.push(event));

    laptop.pushTerminals({ type: "upsert", terminal: { ...id, cwd: "/old" } });
    desktop.pushTerminals({ type: "upsert", terminal: { ...id, cwd: "/new" } });
    laptop.pushTerminals({ type: "remove", ...id });
    expect(told.at(-1)).toEqual({ type: "upsert", terminal: { ...id, cwd: "/new" } });

    desktop.pushTerminals({ type: "remove", ...id });
    expect(told.at(-1)).toEqual({ type: "remove", ...id });
  });

  it("Given a project or Space by the merged list's name for it, when its machine is asked for, then it is that machine's client and own id, as it is now", async () => {
    const { laptop, client, desktop, setStatus } = await clustered();
    const { machineOf } = client;
    expect(machineOf!("p1")).toEqual({ client: laptop.client, id: "p1", machine: null });
    const theirs = machineOf!("env-desktop:p1");
    expect(theirs).toMatchObject({
      id: "p1",
      machine: { id: "env-desktop", label: "desktop", online: true },
    });
    expect(theirs.client).toBe(desktop.client);
    expect(machineOf!("env-server:p1").machine).toMatchObject({ label: "server", online: false });
    // An id with a colon of its own is this machine's unless a machine is called that.
    expect(machineOf!("odd:p1")).toMatchObject({ id: "odd:p1", machine: null });

    setStatus(cluster([member("env-desktop", "workstation", false)]));
    await client.clusterStatus();
    expect(machineOf!("env-desktop:p1").machine).toMatchObject({
      label: "workstation",
      online: false,
    });
    setStatus(cluster([]));
    await client.clusterStatus();
    const left = machineOf!("env-desktop:p1");
    expect(left).toMatchObject({ id: "p1", machine: { label: "workstation", online: false } });
    await expect(left.client.mcCall("space.list", {})).rejects.toThrow("has left the cluster.");
  });

  it("Given projects at the same path on two machines, when a file of one is written or opened, then it is that project's machine's", async () => {
    const { laptop, desktop, client } = await clustered();
    laptop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], []));
    desktop.pushShell(shell([{ id: "p1", workspaceRoot: "/src/shop" }], []));
    let project: string | null = "env-desktop:p1";
    const files = filesOnMachine(client, () => project);

    await files.writeFile("/src/shop", "a.md", "words");
    await files.localPathFor("/src/shop");
    expect(desktop.calls.splice(0)).toEqual(["writeFile /src/shop a.md", "localPathFor /src/shop"]);
    expect(laptop.calls).toEqual([]);

    project = "p1";
    await files.writeFile("/src/shop", "a.md", "words");
    await files.localPathFor("/src/shop");
    expect(laptop.calls).toEqual(["writeFile /src/shop a.md", "localPathFor /src/shop"]);
    expect(desktop.calls).toEqual([]);
  });

  it("Given every request the client can make, when one is not sent to the machine it is about, then it is listed here with why", () => {
    // Making a client asks nothing of its runtime, so its methods can be read without one.
    const own = makeTuiClient({} as TuiRuntime);
    const merged = makeClusterClient(own, () => own);
    const untouched = (Object.keys(own) as Array<keyof TuiClient>).filter(
      (method) => merged[method] === own[method],
    );

    expect(untouched.toSorted()).toEqual(
      (Object.keys(HOME_ON_PURPOSE) as Array<keyof TuiClient>).toSorted(),
    );
  });
});
