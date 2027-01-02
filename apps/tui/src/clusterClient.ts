import { hiddenTagsOf } from "@hal-c2/client-runtime/state/thread-tags";
import type { ClusterStatus, TerminalSummary } from "@hal-c2/contracts";

import {
  buildTuiRuntime,
  makeTuiClient,
  type OrchestrationShellSnapshot,
  type TuiClient,
  type TuiOptions,
} from "./connection.ts";
import { withChildRequests } from "./orchestrationV2Adapter.ts";

type Shell = OrchestrationShellSnapshot;
type ThreadId = Parameters<TuiClient["interrupt"]>[0];
type ProjectId = Shell["projects"][number]["id"];

interface Machine {
  readonly id: string;
  /** Its own client once it was reached, and from then on; until then one that stands in for it. */
  client: TuiClient;
  reached: boolean;
  /** Its list: its own, or what this machine's MC last heard of it until its own came. */
  shell: Shell | null;
  /** The list is from before the machine went away, so what a machine in reach says counts more. */
  stale: boolean;
  stop: () => void;
  /** Stops following what this machine's MC heard of it. */
  stopHearsay: () => void;
  connected: boolean;
  /** Its MC keeps project pins and archives (`capabilities.projectOrganization`). */
  projectOrganization: boolean;
  /** Its MC can start a fresh session in a thread (`capabilities.threadFreshSessions`). */
  freshSessions: boolean;
  /** The tags its settings hide, null for none; undefined until it has said. */
  hiddenTags: ReadonlyArray<string> | null | undefined;
}

/** What a client holds, or follows across a lost connection: this needs no machine in reach. */
const HOLDS = /^(?:subscribe|follow|peek|loadOlder|getAttachment|dispose)/;

/**
 * Stands in for the client of a machine that cannot be asked, so that what is asked about its
 * projects is refused with why, instead of asking another machine: a call rejects with
 * `reason`. `kept` is the machine's own client, which still has what it held; without one a
 * subscription brings nothing.
 */
const absentClient = (reason: string, kept?: TuiClient): TuiClient =>
  new Proxy({} as TuiClient, {
    get: (_, name) => {
      const method = String(name);
      if (kept && HOLDS.test(method)) return kept[method as keyof TuiClient];
      if (/^(?:subscribe|follow)/.test(method)) return () => () => {};
      if (method === "peekThread") return () => null;
      if (method === "loadOlderThreadTurns") return () => false;
      if (method === "dispose") return () => Promise.resolve();
      return () => Promise.reject(new Error(reason));
    },
  });

/**
 * Which machine a project of the merged list is on: the environment id its name starts with, or
 * "" for one of this machine's own. It holds from before the cluster is known until after the
 * machine left, when the list no longer has the project.
 */
export const machineOfProject = (projectId: string): string =>
  projectId.slice(0, Math.max(0, projectId.indexOf(":")));

/**
 * One client over every machine of a cluster. An MC serves its own projects
 * and threads, so each connected member gets a client of its own (`connect`,
 * through the MC this terminal is paired with); this merges their shells into
 * one list that names each row's machine, and sends each request to the
 * machine that owns what it is about. A machine on its own passes through.
 *
 * Project ids are a machine's own, so two machines may use the same one. In the
 * merged list another member's project goes by `<environment id>:<its id>`
 * (`projectKey`), and gets its own id back when its machine is asked about it.
 *
 * A thread keeps its id when it moves, so its subscription follows it to the
 * machine that owns it now.
 */
export function makeClusterClient(
  home: TuiClient,
  connect: (environmentId: string) => TuiClient,
): TuiClient {
  let status: Extract<ClusterStatus, { clustered: true }> | null = null;
  let homeShell: Shell | null = null;
  /** The other members with a client, by environment id; none for one the user switched off. */
  const members = new Map<string, Machine>();
  /** What every other member seen so far is called, one that has left or never answered too. */
  const labels = new Map<string, string>();
  const shellListeners = new Set<(snapshot: Shell) => void>();
  const threadSubscriptions = new Set<{
    readonly threadId: ThreadId;
    readonly follow: (client: TuiClient) => () => void;
    client: TuiClient;
    stop: () => void;
    /** Why the thread's machine cannot be reached, as last shown; told again when it changes. */
    unreachable: string | null;
    retell: () => void;
  }>();
  /** Each follower of the machines' terminals, told when a machine comes or goes. */
  const terminalFollowers = new Set<() => void>();
  /** What is on screen: the thread last opened, and the project of a draft open over it. */
  let viewedThread: string | null = null;
  let viewedProject: string | null = null;
  let stopHome: (() => void) | null = null;
  let stopConnection: (() => void) | null = null;

  /**
   * The machine a thread lives on. Late in a move both ends list it: the one it is
   * going to holds it by then, whether or not the one it is leaving is still there to let go.
   * One no machine lists yet is where a link to it found it (`findThread`), or a side chat of it
   * was made.
   */
  const foundOn = new Map<string, string>();
  /** The machines' lists, in the order they count for a thread that several of them have. */
  const byWord = <Part extends { readonly stale: boolean }>(parts: ReadonlyArray<Part>) =>
    parts.toSorted((a, b) => Number(a.stale) - Number(b.stale));
  /** Null for this machine. */
  const ownerOf = (threadId: string): Machine | null => {
    const here = { machine: null, shell: homeShell, stale: false };
    const others = [...members.values()].map((machine) => ({
      machine,
      shell: machine.shell,
      stale: machine.stale,
    }));
    const rows = byWord([here, ...others]).flatMap(({ machine, shell }) => {
      const thread = shell?.threads.find((row) => row.id === threadId && !row.movedTo);
      return thread ? [{ machine, thread }] : [];
    });
    const listed = rows.find(({ thread }) => !thread.moving) ?? rows[0];
    return listed ? listed.machine : (members.get(foundOn.get(threadId) ?? "") ?? null);
  };
  /** The client a request to `machine` goes through: one that is away refuses it at once. */
  const asked = (machine: Machine): TuiClient =>
    machine.connected
      ? machine.client
      : absentClient(`${labels.get(machine.id)} is offline.`, machine.client);
  const clientForThread = (threadId: string): TuiClient => {
    const machine = ownerOf(threadId);
    return machine ? asked(machine) : home;
  };
  /** Who holds a thread and tells of it, in reach or not. */
  const holderOf = (threadId: string): TuiClient => ownerOf(threadId)?.client ?? home;
  /** Why a machine without a client cannot be asked. */
  const absence = (id: string): string =>
    status?.members.some((member) => member.id === id && member.off)
      ? `${labels.get(id)} is switched off.`
      : `${labels.get(id)} has left the cluster.`;
  /** The client of a machine by its id; one that left is not mistaken for this one. */
  const clientOn = (machineId: string | null): TuiClient => {
    const label = labels.get(machineId ?? "");
    if (label === undefined) return home;
    const machine = members.get(machineId!);
    return machine ? asked(machine) : absentClient(absence(machineId!));
  };
  /** What the merged list calls a project of the machine `machineId`. */
  const projectKey = (machineId: string, projectId: string) =>
    (labels.has(machineId) ? `${machineId}:${projectId}` : projectId) as ProjectId;
  /**
   * The machine a project of the merged list is on, the project's id there, and `named`: its
   * answers as the merged list names their project, also once it has left the cluster.
   */
  const projectOwner = (key: string) => {
    for (const id of labels.keys()) {
      if (!key.startsWith(`${id}:`)) continue;
      const machine = members.get(id);
      const client = machine
        ? asked(machine)
        : absentClient(`This project's MC cannot be reached: ${absence(id)}`);
      const named = <Row extends { readonly projectId: ProjectId }>(row: Row): Row => ({
        ...row,
        projectId: projectKey(id, row.projectId),
      });
      return { client, projectId: key.slice(id.length + 1) as ProjectId, named };
    }
    const named = <Row extends { readonly projectId: ProjectId }>(row: Row): Row => row;
    return { client: home, projectId: key as ProjectId, named };
  };
  /** Ask the machine of the project `input` is about, by the id it knows the project by. */
  const askOwner = <Input extends { readonly projectId: ProjectId }, Answer>(
    input: Input,
    ask: (client: TuiClient, input: Input) => Answer,
  ): Answer => {
    const { client, projectId } = projectOwner(input.projectId);
    return ask(client, { ...input, projectId });
  };
  /** A thread as `client` tells it, naming its project as the merged list does. */
  const keyed = <Row extends { readonly projectId: ProjectId }>(
    client: TuiClient,
    row: Row,
  ): Row => {
    for (const member of members.values()) {
      if (member.client === client) {
        return { ...row, projectId: projectKey(member.id, row.projectId) };
      }
    }
    return row;
  };
  /** The machine of the thread on screen, wherever it has moved to since it was opened. */
  const threadClient = (): TuiClient =>
    viewedThread === null ? home : clientForThread(viewedThread);
  /** The machine of what is on screen: where a path that exists on several is meant. */
  const current = (): TuiClient =>
    viewedProject === null ? threadClient() : projectOwner(viewedProject).client;
  const hasPath = (shell: Shell | null, cwd: string) =>
    shell !== null &&
    (shell.projects.some((project) => project.workspaceRoot === cwd) ||
      shell.threads.some((thread) => thread.worktreePath === cwd));
  const clientForPath = (cwd: string | undefined): TuiClient => {
    if (cwd === undefined || labels.size === 0) return home;
    const owners = [
      ...(hasPath(homeShell, cwd) ? [home] : []),
      ...[...members.values()].filter((machine) => hasPath(machine.shell, cwd)).map(asked),
    ];
    return owners.length === 1 ? owners[0]! : current();
  };
  /** The machine a checkout of the project `projectId` is on; by its path when none is known. */
  const clientForCheckout = (cwd: string, projectId: string | null): TuiClient =>
    projectId === null ? clientForPath(cwd) : projectOwner(projectId).client;

  /**
   * Where the threads went that left these machines (by environment id) for one with no list
   * here. A thread that moved on again is followed; one its machine here no longer lists was
   * deleted there, and one listed here after all lives here: neither is among them.
   */
  const movedAway = (shells: ReadonlyMap<string, Shell>): NonNullable<Shell["movedAway"]> => {
    const all = [...shells.values()].flatMap((shell) => shell.threads);
    const here = new Set(all.filter((row) => !row.movedTo).map((row) => row.id));
    const away = new Map<string, NonNullable<Shell["threads"][number]["movedTo"]>>();
    for (const row of all) {
      if (here.has(row.id) || away.has(row.id)) continue;
      let target = row.movedTo;
      const seen = new Set<string>();
      while (target && shells.has(target.environmentId) && !seen.has(target.environmentId)) {
        seen.add(target.environmentId);
        target = shells.get(target.environmentId)!.threads.find((t) => t.id === row.id)?.movedTo;
      }
      if (!target || shells.has(target.environmentId)) continue;
      // Named as the cluster names it now: a machine can be renamed.
      const member = status?.members.find(({ id }) => id === target.environmentId);
      away.set(row.id, member ? { ...target, label: member.label } : target);
    }
    return [...away].map(([id, movedTo]) => ({ id: id as ThreadId, movedTo }));
  };

  const hiddenOn = (machine: Machine | undefined) =>
    machine?.hiddenTags === undefined ? {} : { hiddenTags: machine.hiddenTags };

  const merged = (): Shell | null => {
    if (homeShell === null) return null;
    if (status === null || status.members.length === 0) {
      if (!homeShell.threads.some((thread) => thread.movedTo)) return homeShell;
      return {
        ...homeShell,
        threads: homeShell.threads.filter((thread) => !thread.movedTo),
        movedAway: movedAway(new Map([[status?.id ?? "", homeShell]])),
      };
    }
    const parts = [
      { id: status.id, label: status.label, shell: homeShell, stale: false, offline: false },
      // Named as the cluster names them now: a machine can be renamed.
      ...status.members.flatMap(({ id, label, connected }) => {
        const machine = members.get(id);
        if (!machine?.shell) return [];
        return [{ id, label, shell: machine.shell, stale: machine.stale, offline: !connected }];
      }),
    ];
    const threads = new Map<string, Shell["threads"][number]>();
    for (const { id, label, shell, offline } of byWord(parts)) {
      for (const thread of shell.threads) {
        // The row a machine keeps for a thread that left only says where it went.
        if (thread.movedTo) continue;
        // Late in a move both ends list it: it lives on the one it is going to (clientForThread).
        const listed = threads.get(thread.id);
        if (listed && (thread.moving || !listed.moving)) continue;
        threads.set(thread.id, {
          ...thread,
          projectId: projectKey(id, thread.projectId),
          machine: label,
          ...(offline ? { offline } : {}),
        });
      }
    }
    return {
      ...homeShell,
      projects: parts.flatMap(({ id, label, shell }) =>
        shell.projects.map((project) => ({
          ...project,
          id: projectKey(id, project.id),
          machine: label,
          machineId: id,
        })),
      ),
      threads: withChildRequests([...threads.values()]),
      settledLeftOut: parts.flatMap(({ id, shell }) =>
        (shell.settledLeftOut ?? []).map((left) => ({
          ...left,
          projectId: projectKey(id, left.projectId),
        })),
      ),
      movedAway: movedAway(new Map(parts.map(({ id, shell }) => [id, shell]))),
      machines: [
        { id: status.id, label: status.label, online: true },
        ...status.members.map(({ id, label, connected, off }) => ({
          id,
          label,
          online: connected,
          ...(off ? { off } : {}),
          ...(members.get(id)?.projectOrganization ? { projectOrganization: true } : {}),
          ...(members.get(id)?.freshSessions ? { freshSessions: true } : {}),
          ...hiddenOn(members.get(id)),
        })),
      ],
    };
  };

  /** Why the machine of `client` cannot be reached: it is listed, but out of the cluster. */
  const unreachable = (client: TuiClient): string | null => {
    const id = [...members.values()].find((machine) => machine.client === client)?.id;
    const member = status?.members.find((listed) => listed.id === id);
    return member && !member.connected
      ? `This thread's MC cannot be reached: ${member.label} has left the cluster.`
      : null;
  };

  const changed = () => {
    for (const subscription of threadSubscriptions) {
      const client = holderOf(subscription.threadId);
      if (client !== subscription.client) {
        subscription.stop();
        subscription.client = client;
        subscription.stop = subscription.follow(client);
      }
      // The thread stays as it was while its machine is away, and says so.
      const reason = unreachable(client);
      if (reason === subscription.unreachable) continue;
      subscription.unreachable = reason;
      subscription.retell();
    }
    const snapshot = merged();
    if (snapshot) for (const listener of shellListeners) listener(snapshot);
  };

  const askWhatItKeeps = (machine: Machine) =>
    void machine.client.getServerConfig().then(
      ({ environment }) => {
        const keeps = environment?.capabilities?.projectOrganization === true;
        const fresh = environment?.capabilities?.threadFreshSessions === true;
        if (keeps === machine.projectOrganization && fresh === machine.freshSessions) return;
        machine.projectOrganization = keeps;
        machine.freshSessions = fresh;
        changed();
      },
      () => {
        // It is asked again when it is back.
      },
    );

  const join = (id: string): Machine => {
    const machine: Machine = {
      id,
      client: absentClient(`${labels.get(id)} is offline.`),
      reached: false,
      shell: null,
      stale: false,
      stop: () => {},
      stopHearsay: () => {},
      connected: false,
      projectOrganization: false,
      freshSessions: false,
      hiddenTags: undefined,
    };
    members.set(id, machine);
    return machine;
  };
  /** Lists a member not reached yet as this machine's MC last heard it. */
  const hear = (machine: Machine) => {
    machine.stopHearsay = home.subscribePeerShell(machine.id, (snapshot) => {
      machine.shell = snapshot;
      changed();
    });
  };
  /** Gives a member in reach its own client; what was heard of it stays until its list comes. */
  const reach = (machine: Machine) => {
    const client = connect(machine.id);
    Object.assign(machine, { client, reached: true });
    const stopSettings = client.subscribeServerSettings((settings) => {
      const hiddenTags = hiddenTagsOf(settings);
      if (Bun.deepEquals(hiddenTags, machine.hiddenTags)) return;
      machine.hiddenTags = hiddenTags;
      changed();
    });
    // A client that already has its shell says so while it is being subscribed to.
    const stopShell = client.subscribeShell((snapshot) => {
      machine.stopHearsay();
      machine.shell = snapshot;
      machine.stale = !machine.connected;
      changed();
    });
    machine.stop = () => {
      stopShell();
      stopSettings();
    };
  };

  /**
   * Follow the cluster as the MC reports it: a client per member reached, none for one that left
   * or that the user switched off.
   */
  const apply = (next: ClusterStatus): ClusterStatus => {
    // It is read often, by several pages at once: a new list would wipe what the user was told.
    if (status !== null && Bun.deepEquals(next, status)) return next;
    status = next.clustered ? next : null;
    const all = status?.members ?? [];
    for (const { id, label } of all) labels.set(id, label);
    const listed = new Map(all.filter(({ off }) => !off).map((member) => [member.id, member]));
    for (const [id, machine] of members) {
      if (listed.has(id)) continue;
      machine.stop();
      machine.stopHearsay();
      void machine.client.dispose();
      members.delete(id);
    }
    for (const member of listed.values()) {
      const known = members.get(member.id);
      const machine = known ?? join(member.id);
      const back = member.connected && !machine.connected;
      machine.connected = member.connected;
      if (!member.connected) machine.stale = true;
      if (!member.connected && !known) hear(machine);
      if (member.connected && !machine.reached) reach(machine);
      // Maybe updated while it was away.
      if (back) askWhatItKeeps(machine);
    }
    for (const follow of terminalFollowers) follow();
    changed();
    return next;
  };
  // Answers may come out of order. A read asked before the last change answered, or before a
  // read already heard, says how things were: applied, it would bring back a machine switched off.
  let asks = 0;
  let heard = 0;
  const read = () => {
    const asked = ++asks;
    return home.clusterStatus().then((next) => {
      if (asked < heard) return next;
      heard = asked;
      return apply(next);
    });
  };
  const change = (answer: Promise<ClusterStatus>) =>
    answer.then((next) => {
      heard = ++asks;
      return apply(next);
    });
  const refresh = () =>
    read().then(
      () => undefined,
      () => {
        // An older server has no cluster: this machine stays on its own.
      },
    );

  return {
    // A method with no line below goes to this machine's MC, whatever it is about:
    // clusterClient.test.ts lists the ones that should, and fails for any other.
    ...home,
    // The host reads the cluster whenever the MC says a machine came or went (`subscribeCluster`),
    // which is what keeps the members here current between reconnections.
    clusterStatus: read,
    clusterJoin: (link) => change(home.clusterJoin(link)),
    clusterRemove: (id) => change(home.clusterRemove(id)),
    clusterSwitch: (id, on) => change(home.clusterSwitch(id, on)),
    subscribeShell: (onSnapshot) => {
      shellListeners.add(onSnapshot);
      stopHome ??= home.subscribeShell((snapshot) => {
        homeShell = snapshot;
        changed();
      });
      // Read the cluster on every (re)connection: members may have come and gone meanwhile.
      stopConnection ??= home.subscribeConnection((phase) => {
        if (phase === "connected") void refresh();
      });
      return () => {
        shellListeners.delete(onSnapshot);
      };
    },
    subscribeThread: (threadId, onThread, options) => {
      const client = holderOf(threadId);
      if (!options?.beside) viewedThread = threadId;
      let last: Parameters<typeof onThread> | null = null;
      const tell = () => {
        if (last === null) return;
        const [thread, page] = last;
        onThread(thread, { ...page, unreachable: subscription.unreachable });
      };
      const follow = (from: TuiClient) =>
        from.subscribeThread(threadId, (thread, page) => {
          last = [keyed(from, thread), page];
          tell();
        });
      const subscription = {
        threadId,
        follow,
        client,
        stop: () => {},
        unreachable: unreachable(client),
        retell: tell,
      };
      subscription.stop = follow(client);
      threadSubscriptions.add(subscription);
      return () => {
        threadSubscriptions.delete(subscription);
        subscription.stop();
      };
    },
    readSettledThreads: async (ask) => {
      const answering: Array<Promise<ReadonlyArray<string>>> = [];
      if ("projectIds" in ask) {
        const owners = Map.groupBy(
          ask.projectIds.map((id) => projectOwner(id)),
          ({ client }) => client,
        );
        for (const [client, projects] of owners) {
          const projectIds = projects.map(({ projectId }) => projectId);
          answering.push(client.readSettledThreads({ ...ask, projectIds }));
        }
      } else {
        // Which machine has a thread nobody lists is not known here: each answers with its own.
        if (homeShell?.settledLeftOut?.length) answering.push(home.readSettledThreads(ask));
        for (const machine of members.values())
          if (machine.shell?.settledLeftOut?.length)
            answering.push(asked(machine).readSettledThreads(ask));
      }
      // One machine out of reach keeps no other's threads from the list.
      const answers = await Promise.allSettled(answering);
      const failed = answers.find((answer) => answer.status === "rejected");
      if (failed) throw failed.reason;
      return answers.flatMap((answer) => (answer.status === "fulfilled" ? answer.value : []));
    },
    findThread: async (threadId, environmentId, signal) => {
      const machine = members.get(environmentId);
      const found = await (machine?.reached ? machine.client : home).findThread(
        threadId,
        environmentId,
        signal,
      );
      if (found === "open" && members.has(environmentId)) foundOn.set(threadId, environmentId);
      return found;
    },
    loadOlderThreadTurns: (threadId, goal) =>
      clientForThread(threadId).loadOlderThreadTurns(threadId, goal),
    peekThread: (threadId) => {
      const client = holderOf(threadId);
      const thread = client.peekThread(threadId);
      return thread && keyed(client, thread);
    },
    moveDestinations: (threadId) => clientForThread(threadId).moveDestinations(threadId),
    // `input.projectId` is the destination's own, as the MC offered it; the project the
    // thread landed in is named as the merged list names it.
    moveThread: (input) =>
      clientForThread(input.threadId)
        .moveThread(input)
        .then((result) =>
          result.status === "moved"
            ? { ...result, projectId: projectKey(result.environmentId, result.projectId) }
            : result,
        ),
    placeThread: (input) =>
      home
        .placeThread({ ...input, projectId: projectOwner(input.projectId).projectId })
        .then((placement) => ({
          ...placement,
          projectId: projectKey(placement.environmentId, placement.projectId),
        })),
    subscribeTerminal: (input, ...rest) =>
      clientForThread(input.threadId).subscribeTerminal(input, ...rest),
    sendReply: (thread, ...rest) => clientForThread(thread.id).sendReply(thread, ...rest),
    uploadFile: (machineId, ...rest) => clientOn(machineId).uploadFile(machineId, ...rest),
    discardUpload: (machineId, attachmentId) =>
      clientOn(machineId).discardUpload(machineId, attachmentId),
    implementPlan: (thread, planId) => clientForThread(thread.id).implementPlan(thread, planId),
    createThread: (input) => askOwner(input, (client, theirs) => client.createThread(theirs)),
    updateProject: (projectId, change) => {
      const owner = projectOwner(projectId);
      return owner.client.updateProject(owner.projectId, change);
    },
    deleteProject: (projectId) => {
      const owner = projectOwner(projectId);
      return owner.client.deleteProject(owner.projectId);
    },
    // Every later request about a row is made with the project id the row carries.
    listPullRequests: async (projectId, options) => {
      const { client, projectId: theirs, named } = projectOwner(projectId);
      const listing = await client.listPullRequests(theirs, options);
      return {
        ...listing,
        entries: listing.entries.map(named),
        errors: listing.errors.map(named),
      };
    },
    linkedThreads: async (ref) => {
      const { client, projectId, named } = projectOwner(ref.projectId);
      return { threads: (await client.linkedThreads({ ...ref, projectId })).threads.map(named) };
    },
    linkPullRequest: (threadId, link) => clientForThread(threadId).linkPullRequest(threadId, link),
    unlinkPullRequest: (threadId, link) =>
      clientForThread(threadId).unlinkPullRequest(threadId, link),
    watchPullRequest: (threadId, ...rest) =>
      clientForThread(threadId).watchPullRequest(threadId, ...rest),
    pullRequestDetail: async (ref) => {
      const { client, projectId, named } = projectOwner(ref.projectId);
      return named(await client.pullRequestDetail({ ...ref, projectId }));
    },
    pullRequestDiff: (ref) => askOwner(ref, (client, theirs) => client.pullRequestDiff(theirs)),
    pullRequestActivity: (ref) =>
      askOwner(ref, (client, theirs) => client.pullRequestActivity(theirs)),
    replyToThread: (input) => askOwner(input, (client, theirs) => client.replyToThread(theirs)),
    setThreadResolution: (input) =>
      askOwner(input, (client, theirs) => client.setThreadResolution(theirs)),
    runPullRequestAction: (input) =>
      askOwner(input, (client, theirs) => client.runPullRequestAction(theirs)),
    reviewerCandidates: (input) =>
      askOwner(input, (client, theirs) => client.reviewerCandidates(theirs)),
    requestReviewers: (input) =>
      askOwner(input, (client, theirs) => client.requestReviewers(theirs)),
    labelCandidates: (ref) => askOwner(ref, (client, theirs) => client.labelCandidates(theirs)),
    setLabels: (input) => askOwner(input, (client, theirs) => client.setLabels(theirs)),
    interrupt: (threadId, runId) => clientForThread(threadId).interrupt(threadId, runId),
    stopWithoutRun: (threadId) => clientForThread(threadId).stopWithoutRun(threadId),
    stopSubagent: (threadId, ...rest) => clientForThread(threadId).stopSubagent(threadId, ...rest),
    interruptibleRun: (threadId) => clientForThread(threadId).interruptibleRun(threadId),
    forceStop: (threadId, runId) => clientForThread(threadId).forceStop(threadId, runId),
    allowSandboxHost: (threadId, itemId) =>
      clientForThread(threadId).allowSandboxHost(threadId, itemId),
    resumeQueue: (threadId) => clientForThread(threadId).resumeQueue(threadId),
    sendQueuedNow: (threadId, ...rest) =>
      clientForThread(threadId).sendQueuedNow(threadId, ...rest),
    editQueued: (threadId, ...rest) => clientForThread(threadId).editQueued(threadId, ...rest),
    removeQueued: (threadId, runId) => clientForThread(threadId).removeQueued(threadId, runId),
    resumeRun: (threadId, runId) => clientForThread(threadId).resumeRun(threadId, runId),
    approve: (threadId, ...rest) => clientForThread(threadId).approve(threadId, ...rest),
    respondUserInput: (threadId, ...rest) =>
      clientForThread(threadId).respondUserInput(threadId, ...rest),
    setRuntimeMode: (threadId, mode) => clientForThread(threadId).setRuntimeMode(threadId, mode),
    setInteractionMode: (threadId, mode) =>
      clientForThread(threadId).setInteractionMode(threadId, mode),
    setThreadModel: (threadId, modelSelection, selectionBase) =>
      clientForThread(threadId).setThreadModel(threadId, modelSelection, selectionBase),
    renameThread: (threadId, title) => clientForThread(threadId).renameThread(threadId, title),
    regenerateThreadTitle: (threadId, requestId) =>
      clientForThread(threadId).regenerateThreadTitle(threadId, requestId),
    startSideChat: async (threadId, runs) => {
      const machineId = [...members].find(([, machine]) => machine === ownerOf(threadId))?.[0];
      const chat = await clientForThread(threadId).startSideChat(threadId, runs);
      // Asked about before its thread's row names it.
      if (machineId !== undefined) foundOn.set(chat, machineId);
      return chat;
    },
    mergeThreadBack: (forkId, ...rest) => clientForThread(forkId).mergeThreadBack(forkId, ...rest),
    moveThreadToCheckout: (threadId, checkout) =>
      clientForThread(threadId).moveThreadToCheckout(threadId, checkout),
    setLimitRecovery: (threadId, recovery) =>
      clientForThread(threadId).setLimitRecovery(threadId, recovery),
    archiveThread: (threadId) => clientForThread(threadId).archiveThread(threadId),
    unarchiveThread: (threadId) => clientForThread(threadId).unarchiveThread(threadId),
    deleteThread: (threadId) => clientForThread(threadId).deleteThread(threadId),
    settleThread: (threadId) => clientForThread(threadId).settleThread(threadId),
    unsettleThread: (threadId) => clientForThread(threadId).unsettleThread(threadId),
    restoreThreadPlace: (threadId, place) =>
      clientForThread(threadId).restoreThreadPlace(threadId, place),
    snoozeThread: (threadId, until) => clientForThread(threadId).snoozeThread(threadId, until),
    unsnoozeThread: (threadId) => clientForThread(threadId).unsnoozeThread(threadId),
    visitThread: (threadId, visitedAt) =>
      clientForThread(threadId).visitThread(threadId, visitedAt),
    markThreadUnread: (threadId) => clientForThread(threadId).markThreadUnread(threadId),
    setThreadAutoSettle: (threadId, enabled) =>
      clientForThread(threadId).setThreadAutoSettle(threadId, enabled),
    stopSession: (threadId) => clientForThread(threadId).stopSession(threadId),
    retryWorktreeSetup: (threadId) => clientForThread(threadId).retryWorktreeSetup(threadId),
    subscribeWorktreeSetup: (threadId, onSetup) =>
      clientForThread(threadId).subscribeWorktreeSetup(threadId, onSetup),
    revertCheckpoint: (threadId, turnCount, restoreFiles) =>
      restoreFiles === undefined
        ? clientForThread(threadId).revertCheckpoint(threadId, turnCount)
        : clientForThread(threadId).revertCheckpoint(threadId, turnCount, restoreFiles),
    getTurnDiff: (threadId, toTurnCount) =>
      clientForThread(threadId).getTurnDiff(threadId, toTurnCount),
    getFullThreadDiff: (threadId, toTurnCount) =>
      clientForThread(threadId).getFullThreadDiff(threadId, toTurnCount),
    getCommandOutput: (threadId, ...rest) =>
      clientForThread(threadId).getCommandOutput(threadId, ...rest),
    getFileChangeDiff: (threadId, itemId) =>
      clientForThread(threadId).getFileChangeDiff(threadId, itemId),
    searchThread: (input) => clientForThread(input.threadId).searchThread(input),
    // Each machine searches its own threads; one out of reach is named, and hides no other's.
    // One the user switched off is left out: its threads are not listed either.
    searchMessages: async (query) => {
      const others = (status?.members ?? [])
        .filter(({ off }) => !off)
        .map(({ id, label }) => ({ label, machine: members.get(id) }));
      const [here, ...there] = await Promise.allSettled([
        home.searchMessages(query),
        ...others.map(async ({ machine }) => {
          if (!machine?.connected) throw new Error("not connected");
          return machine.client.searchMessages(query);
        }),
      ]);
      const answers = [here!, ...there].flatMap((one) =>
        one.status === "fulfilled" ? [one.value] : [],
      );
      if (here!.status === "rejected" && answers.length === 0) throw here!.reason;
      const silent = others.flatMap(({ label }, at) =>
        there[at]!.status === "rejected" ? [label] : [],
      );
      return {
        matches: answers.flatMap(({ matches }) => matches),
        unasked:
          here!.status === "rejected" ? [status?.label ?? "this machine", ...silent] : silent,
      };
    },
    listPreviews: (threadId) => clientForThread(threadId).listPreviews(threadId),
    openPreview: (threadId, url) => clientForThread(threadId).openPreview(threadId, url),
    refreshPreview: (threadId, tabId) => clientForThread(threadId).refreshPreview(threadId, tabId),
    closePreview: (threadId, tabId) => clientForThread(threadId).closePreview(threadId, tabId),
    terminalOpen: (input) => clientForThread(input.threadId).terminalOpen(input),
    terminalWrite: (threadId, ...rest) =>
      clientForThread(threadId).terminalWrite(threadId, ...rest),
    terminalResize: (threadId, ...rest) =>
      clientForThread(threadId).terminalResize(threadId, ...rest),
    terminalClear: (threadId, terminalId) =>
      clientForThread(threadId).terminalClear(threadId, terminalId),
    terminalRestart: (input) => clientForThread(input.threadId).terminalRestart(input),
    terminalClose: (threadId, terminalId) =>
      clientForThread(threadId).terminalClose(threadId, terminalId),
    listTerminalIds: (threadId) => clientForThread(threadId).listTerminalIds(threadId),
    // An MC tells only its own terminals. A snapshot is the whole list to whoever hears it, so
    // one machine's is told with what the others last said.
    subscribeTerminalMetadata: (onEvent) => {
      const machines = new Map<
        TuiClient,
        { readonly terminals: Map<string, TerminalSummary>; stop: () => void }
      >();
      const tellAll = () =>
        onEvent({
          type: "snapshot",
          terminals: [...machines.values()].flatMap(({ terminals }) => [...terminals.values()]),
        });
      const keyOf = (terminal: { readonly threadId: string; readonly terminalId: string }) =>
        JSON.stringify([terminal.threadId, terminal.terminalId]);
      const follow = () => {
        const clients = [home, ...[...members.values()].map((machine) => machine.client)];
        for (const [client, machine] of machines) {
          if (clients.includes(client)) continue;
          machine.stop();
          machines.delete(client);
          tellAll();
        }
        for (const client of clients) {
          if (machines.has(client)) continue;
          const terminals = new Map<string, TerminalSummary>();
          const machine = { terminals, stop: () => {} };
          machines.set(client, machine);
          machine.stop = client.subscribeTerminalMetadata((event) => {
            if (event.type === "remove") terminals.delete(keyOf(event));
            else if (event.type === "upsert") terminals.set(keyOf(event.terminal), event.terminal);
            else {
              terminals.clear();
              for (const terminal of event.terminals) terminals.set(keyOf(terminal), terminal);
              return tellAll();
            }
            // Late in a move both ends have the terminal: it is gone once neither does.
            const left =
              event.type === "remove" &&
              [...machines.values()]
                .map((other) => other.terminals.get(keyOf(event)))
                .find(Boolean);
            onEvent(left ? { type: "upsert", terminal: left } : event);
          });
        }
      };
      follow();
      terminalFollowers.add(follow);
      return () => {
        terminalFollowers.delete(follow);
        for (const machine of machines.values()) machine.stop();
      };
    },
    // An attachment belongs to the thread on screen, unless it is asked for by its own.
    getAttachmentUrl: (attachmentId, file, ofThread) =>
      (ofThread === undefined ? threadClient() : clientForThread(ofThread)).getAttachmentUrl(
        attachmentId,
        file,
      ),
    getAttachmentImage: (attachmentId, resolvedUrl) =>
      threadClient().getAttachmentImage(attachmentId, resolvedUrl),
    viewProject: (projectId) => {
      viewedProject = projectId;
    },
    browseFilesystem: (partialPath, cwd) => clientForPath(cwd).browseFilesystem(partialPath, cwd),
    // A checkout named with its project is on that project's machine, whatever is on screen.
    subscribeVcsStatus: (cwd, onStatus, projectId) =>
      clientForCheckout(cwd, projectId ?? null).subscribeVcsStatus(cwd, onStatus),
    subscribeProjectClones: (cwd, onClones) => {
      const client = clientForPath(cwd);
      return client.subscribeProjectClones(cwd, (clones) =>
        onClones(clones.map((clone) => keyed(client, clone))),
      );
    },
    refreshVcsStatus: (cwd, projectId) =>
      clientForCheckout(cwd, projectId ?? null).refreshVcsStatus(cwd),
    initRepository: (cwd) => clientForPath(cwd).initRepository(cwd),
    createRef: (cwd, refName) => clientForPath(cwd).createRef(cwd, refName),
    createWorktree: (cwd, baseRef, newRef, projectId) =>
      clientForCheckout(cwd, projectId ?? null).createWorktree(cwd, baseRef, newRef),
    removeWorktree: (cwd, path, projectId) =>
      clientForCheckout(cwd, projectId ?? null).removeWorktree(cwd, path),
    // Asked for a thread's project, whichever project a draft over it is in.
    resolvePullRequest: (cwd, reference, projectId) =>
      clientForCheckout(cwd, projectId).resolvePullRequest(cwd, reference, projectId),
    preparePullRequest: (input, projectId) =>
      clientForCheckout(input.cwd, projectId).preparePullRequest(input, projectId),
    reviewDiff: (cwd, ...rest) => clientForPath(cwd).reviewDiff(cwd, ...rest),
    branchCommits: (cwd, projectId) =>
      clientForCheckout(cwd, projectId).branchCommits(cwd, projectId),
    commitDiff: (cwd, sha, ignoreWhitespace, projectId) =>
      clientForCheckout(cwd, projectId).commitDiff(cwd, sha, ignoreWhitespace, projectId),
    commitLink: (cwd, url, projectId) =>
      clientForCheckout(cwd, projectId).commitLink(cwd, url, projectId),
    runGitStackedAction: (input, onProgress, projectId) =>
      clientForCheckout(input.cwd, projectId ?? null).runGitStackedAction(input, onProgress),
    publishRepository: (input, projectId) =>
      clientForCheckout(input.cwd, projectId).publishRepository(input, projectId),
    // Adding a project names no checkout: that is about this machine's tools.
    discoverSourceControl: (checkout) =>
      checkout
        ? clientForCheckout(checkout.cwd, checkout.projectId).discoverSourceControl()
        : home.discoverSourceControl(),
    machineOf: (key) => {
      const { client, projectId } = projectOwner(key);
      const machineId = machineOfProject(key);
      const label = labels.get(machineId);
      if (label === undefined) return { client: home, id: key, machine: null };
      const online = members.get(machineId)?.connected ?? false;
      return { client, id: projectId, machine: { id: machineId, label, online } };
    },
    onMachine: (environmentId) => {
      if (!labels.has(environmentId)) return home;
      const client = clientOn(environmentId);
      const { browseFilesystem, discoverSourceControl, lookupRepository, cloneRepository } = client;
      return {
        getServerConfig: () => client.getServerConfig(),
        browseFilesystem,
        discoverSourceControl,
        lookupRepository,
        cloneRepository,
        createProject: async (workspaceRoot) =>
          projectKey(environmentId, await client.createProject(workspaceRoot)),
        createNewProject: async (name) => {
          const created = await client.createNewProject(name);
          return { ...created, projectId: projectKey(environmentId, created.projectId) };
        },
        ...(client.listTemplates ? { listTemplates: () => client.listTemplates!() } : {}),
        ...(client.createAppFromTemplate
          ? {
              createAppFromTemplate: async (input) => {
                const created = await client.createAppFromTemplate!(input);
                return { ...created, projectId: projectKey(environmentId, created.projectId) };
              },
            }
          : {}),
      };
    },
    runGitPull: (cwd, projectId) => clientForCheckout(cwd, projectId ?? null).runGitPull(cwd),
    listRefs: (cwd, query, projectId) =>
      clientForCheckout(cwd, projectId ?? null).listRefs(cwd, query),
    followRefs: (cwd, onListed, projectId) =>
      clientForCheckout(cwd, projectId ?? null).followRefs(cwd, onListed),
    switchRef: (cwd, refName) => clientForPath(cwd).switchRef(cwd, refName),
    listEntries: (cwd) => clientForPath(cwd).listEntries(cwd),
    searchFiles: (cwd, query) => clientForPath(cwd).searchFiles(cwd, query),
    searchEntries: (cwd, query, limit) => clientForPath(cwd).searchEntries(cwd, query, limit),
    readFile: (cwd, relativePath) => clientForPath(cwd).readFile(cwd, relativePath),
    // Saved where it was read: by the workspace, also for a full path outside it.
    writeFile: (cwd, relativePath, contents) =>
      clientForPath(cwd).writeFile(cwd, relativePath, contents),
    readFileBase64: (cwd, relativePath) => clientForPath(cwd).readFileBase64(cwd, relativePath),
    // A member on this machine starts the editor itself (`mcCall` to its environment), so
    // the client's own MC may be on another machine. Another member's files are in the
    // folder the client's own MC keeps for it, and that MC starts it.
    // Its config comes in on the member's own socket: the MC has no method that reads it.
    getServerConfig: (cwd, projectId) =>
      (cwd === undefined ? home : clientForCheckout(cwd, projectId ?? null)).getServerConfig(),
    localPathFor: async (path, environmentId) => {
      const owner = environmentId === undefined ? clientForPath(path) : clientOn(environmentId);
      if (owner === home) return home.localPathFor(path);
      const id = [...members.values()].find((machine) => machine.client === owner)?.id;
      const local = await owner.localPathFor(path);
      if (id === undefined) return local;
      return "path" in local ? { ...local, environmentId: id } : home.localPathFor(path, id);
    },
    dispose: async () => {
      stopHome?.();
      stopConnection?.();
      for (const machine of members.values()) {
        machine.stop();
        machine.stopHearsay();
      }
      await Promise.all(
        [home, ...[...members.values()].map((machine) => machine.client)].map((client) =>
          client.dispose(),
        ),
      );
    },
  };
}

/**
 * `client` for the files of the project `projectId` names: they are on that project's machine,
 * whatever else is on screen, though a folder of the same path be on several. Null leaves each
 * path to the machine `client` finds it on.
 */
export function filesOnMachine(client: TuiClient, projectId: () => string | null): TuiClient {
  const at = () => {
    const id = projectId();
    return id === null ? undefined : client.machineOf?.(id);
  };
  const owner = () => at()?.client ?? client;
  return {
    ...client,
    listEntries: (cwd) => owner().listEntries(cwd),
    searchFiles: (cwd, query) => owner().searchFiles(cwd, query),
    readFile: (cwd, path) => owner().readFile(cwd, path),
    readFileBase64: (cwd, path) => owner().readFileBase64(cwd, path),
    writeFile: (cwd, path, contents) => owner().writeFile(cwd, path, contents),
    localPathFor: (path) => {
      const machine = at()?.machine;
      return machine ? client.localPathFor(path, machine.id) : owner().localPathFor(path);
    },
  };
}

/**
 * The terminal's client: this MC's, joined by one per other machine of its
 * cluster, each reached by its environment id over this MC's one connection.
 */
export function connectTui(options: TuiOptions): TuiClient {
  let at = options.origin;
  const origin = () => at;
  const runtime = buildTuiRuntime({
    ...options,
    onRoute: (route) => {
      at = route.origin;
      options.onRoute?.(route);
    },
  });
  return makeClusterClient(makeTuiClient(runtime, origin), (environmentId) =>
    makeTuiClient(buildTuiRuntime({ ...options, environmentId, via: runtime }), origin, false),
  );
}
