// Steps for connections/cluster.feature (@tui): the cluster in settings, and
// invite, join and remove from the command palette, against the fake MC's
// cluster (fakeClient.ts `cluster`).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { makeClusterClient } from "../../../src/clusterClient.ts";
import type { OrchestrationShellSnapshot, TuiClient } from "../../../src/connection.ts";
import { LOCAL_ONLY_HINT } from "../../../src/host/clusterState.ts";
import type { TuiClusterState } from "../../../src/host/clusterState.ts";
import type { TuiSettingsState } from "../../../src/host/settingsState.ts";
import { THEME } from "../../../src/theme.ts";
import { cellAt, expectColour, textAt } from "../design.ts";
import { fakeClient, project, shell, thread, type FakeCluster } from "../fakeClient.ts";
import { vcsStatus } from "../gitWorld.ts";
import { chooseRow, fillField } from "../settingsWorld.ts";
import {
  chooseCommand,
  chooseMenuItem,
  contextMenu,
  listedRow,
  listedTitles,
  openMenu,
  openWorking,
  palette,
  rename,
  rowLineYs,
  selectThread,
  sidebar,
  statusText,
} from "../threadUi.ts";
import { runPaletteCommand, select } from "./controls.steps.ts";
import { openPullRequest } from "./pull-request-actions.steps.ts";
import { answer, pick, serveProviders } from "./slice-repository.steps.ts";
import {
  boot,
  findObject,
  geometry,
  pressKey,
  settle,
  typeText,
  useClient,
  type World,
} from "../world.ts";

/**
 * Set up the fake MC's cluster right before boot, so a step that replaces
 * the fake client first (settings' checkout) keeps it.
 */
const configure = (ctx: World, apply: (cluster: FakeCluster) => void) => {
  const previous = ctx.prepare;
  ctx.prepare = () => {
    previous?.();
    apply((ctx.fake ?? useClient(ctx)).cluster);
  };
};

const clusterRows = (ctx: World) =>
  (ctx.host!.state.get("settings") as TuiSettingsState).groups.find(
    (group) => group.title === "Cluster",
  )?.rows ?? [];

const callsTo = (ctx: World, method: string) =>
  ctx.fake!.calls.filter((call) => call.method === method);

async function openSettings(ctx: World): Promise<string> {
  ctx.host!.dispatch("settings.open");
  return settle(ctx);
}

const member = (label: string, connected: boolean) => ({
  id: `env-${label}`,
  label,
  addresses: [`${label}:47730`],
  connected,
});

step(
  "this machine is clustered with {string}, which is connected, and {string}, which is offline",
  (ctx: World, online: string, offline: string) => {
    configure(ctx, (cluster) => {
      cluster.members = [member(online, true), member(offline, false)];
    });
  },
);

step("this machine is clustered with {string}, which is connected", (ctx: World, label: string) => {
  configure(ctx, (cluster) => {
    cluster.members = [member(label, true)];
  });
});

step(
  "this machine runs {string} and is clustered with {string}, which is connected on {string}",
  (ctx: World, version: string, label: string, theirs: string) => {
    configure(ctx, (cluster) => {
      cluster.version = version;
      cluster.members = [{ ...member(label, true), version: theirs }];
    });
  },
);

step(
  "this machine runs {string} and is clustered with {string}, which is connected on {string} and cannot update saying {string}",
  (ctx: World, version: string, label: string, theirs: string, reason: string) => {
    configure(ctx, (cluster) => {
      cluster.version = version;
      cluster.members = [{ ...member(label, true), version: theirs }];
      cluster.updateRefusals = { [label]: reason };
    });
  },
);

step(
  "the cluster lists a connected member that runs another HAL-C2 version",
  async (ctx: World) => {
    configure(ctx, (cluster) => {
      cluster.version = "1.4.0";
      // One that is away says nothing about what it runs now.
      cluster.members = [
        { ...member("workshop", true), version: "1.3.0\u001b]0;gone\u0007" },
        { ...member("attic", false), version: "1.2.0" },
        { ...member("studio", true), version: "1.4.0" },
      ];
    });
  },
);

step("the user looks at the cluster in settings", async (ctx: World) => {
  await boot(ctx);
  await openSettings(ctx);
});

step("the member shows as connected with the version it runs", async (ctx: World) => {
  const value = (label: string) => clusterRows(ctx).find((row) => row.label === label)?.value;
  expect(value("workshop")).toBe("connected, on 1.3.0");
  expect(value("studio")).toBe("connected");
  expect(await settle(ctx)).toMatch(/workshop\s+connected, on 1\.3\.0/);
});

step("the user is told the two run different versions", async (ctx: World) => {
  const rows = clusterRows(ctx);
  expect(rows.find((row) => row.label === "this machine")?.value).toBe("This machine, on 1.4.0");
  const from = rows.findIndex((row) => row.label === "versions");
  expect(from).toBeGreaterThan(0);
  const told = rows.slice(from).map((row) => row.value);
  expect(told.join(" ")).toStartWith("workshop and this machine run different HAL-C2 versions.");
  // Whole, on as many lines as it needs, and the way out it names works from this page.
  const screen = await settle(ctx);
  for (const line of told) expect(screen).toContain(line);
  await pressKey(ctx, "Ctrl+K");
  await settle(ctx);
  expect(ctx.host!.state.get("palette")).toMatchObject({ open: true });
  await pressKey(ctx, "Escape");
  await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("settings");
  await runPaletteCommand(ctx, "Send this version to the other machines");
  await settle(ctx);
  expect(callsTo(ctx, "clusterUpdate")).toHaveLength(1);
  // Once they run the same, there is nothing to say.
  await openSettings(ctx);
  expect(clusterRows(ctx).map((row) => row.label)).not.toContain("versions");
});

step("the MC is asked to update the other machines", async (ctx: World) => {
  await settle(ctx);
  expect(callsTo(ctx, "clusterUpdate")).toHaveLength(1);
});

step("the MC listens only on loopback", (ctx: World) => {
  configure(ctx, (cluster) => {
    cluster.invite = {
      ...cluster.invite,
      link: "http://127.0.0.1:3773/pair#token=cluster-invite",
      localOnly: true,
    };
  });
});

step("the MC refuses joins saying {string}", (ctx: World, reason: string) => {
  configure(ctx, (cluster) => {
    cluster.joinRefusal = reason;
  });
});

step(
  "the cluster group lists {string} as connected and {string} as offline",
  async (ctx: World, online: string, offline: string) => {
    const screen = await settle(ctx);
    const value = (label: string) => clusterRows(ctx).find((row) => row.label === label)?.value;
    expect(value("this machine")).toBe("This machine");
    expect(value(online)).toBe("connected");
    expect(value(offline)).toBe("offline");
    expect(screen).toContain("Cluster");
    expect(screen).toMatch(new RegExp(`${online}\\s+connected`));
    expect(screen).toMatch(new RegExp(`${offline}\\s+offline`));
  },
);

step("the user picks {string} in the command palette", async (ctx: World, title: string) => {
  await runPaletteCommand(ctx, title);
});

step("the MC is asked for a cluster invite", async (ctx: World) => {
  await settle(ctx);
  expect(callsTo(ctx, "clusterInvite").map((call) => call.args[0])).toEqual([{}]);
});

step("the invite link is copied", (ctx: World) => {
  expect(ctx.clipboard?.at(-1)).toBe(ctx.fake!.cluster.invite.link);
});

step("settings show the invite link", async (ctx: World) => {
  await openSettings(ctx);
  // The link is broken over rows from "invite" up to "expires".
  const rows = clusterRows(ctx);
  const from = rows.findIndex((row) => row.label === "invite");
  const to = rows.findIndex((row) => row.label === "expires");
  expect(from).toBeGreaterThanOrEqual(0);
  const link = rows.slice(from, to).map((row) => row.value);
  expect(link.join("")).toBe(ctx.fake!.cluster.invite.link);
});

step("the user is warned that only this machine can open the invite", async (ctx: World) => {
  await settle(ctx);
  const status = ctx.host!.state.get("status") as { kind: string; text: string };
  expect(status.kind).toBe("warning");
  expect(status.text).toContain(LOCAL_ONLY_HINT);
});

step("the user pastes the invite {string} and presses Enter", async (ctx: World, link: string) => {
  expect(ctx.host!.state.get("mode")).toBe("join");
  expect(geometry(findObject(ctx, "clusterJoinLink")).visible).toBe(true);
  await typeText(ctx, link);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the MC is asked to join with {string}", (ctx: World, link: string) => {
  expect(callsTo(ctx, "clusterJoin").map((call) => call.args[0])).toEqual([link]);
});

step("settings list {string} as connected", async (ctx: World, label: string) => {
  await openSettings(ctx);
  expect(clusterRows(ctx).find((row) => row.label === label)?.value).toBe("connected");
});

step("the prompt has the keys again", async (ctx: World) => {
  await settle(ctx);
  expect(ctx.host!.state.get("mode")).toBe("compose");
  expect(geometry(findObject(ctx, "composerAux")).visible).toBe(false);
});

step("the MC was not asked to join", (ctx: World) => {
  expect(callsTo(ctx, "clusterJoin")).toEqual([]);
});

step("the MC is asked to remove {string}", async (ctx: World, id: string) => {
  await settle(ctx);
  expect(callsTo(ctx, "clusterRemove").map((call) => call.args[0])).toEqual([id]);
});

/** Cluster reads the MC holds back, answered by "the MC answers". */
const heldReads = new WeakMap<World, Array<() => void>>();

step("the terminal has read the cluster", async (ctx: World) => {
  await boot(ctx);
  ctx.host!.dispatch("cluster.refresh");
  await settle(ctx);
});

step("the MC is slow to read its cluster", async (ctx: World) => {
  // Every read from now on answers with the cluster as it is now, once released.
  const earlier = await ctx.fake!.client.clusterStatus();
  const held: Array<() => void> = [];
  heldReads.set(ctx, held);
  ctx.fake!.override(
    "clusterStatus",
    () => new Promise((resolve) => held.push(() => resolve(earlier))),
  );
  ctx.held = (ctx.held ?? 0) + 1;
});

step("the MC answers", async (ctx: World) => {
  for (const release of heldReads.get(ctx)?.splice(0) ?? []) release();
  ctx.held = (ctx.held ?? 1) - 1;
  await settle(ctx);
});

step("{string} joins the cluster", async (ctx: World, label: string) => {
  ctx.fake!.cluster.members = [...ctx.fake!.cluster.members, member(label, true)];
  ctx.fake!.emitCluster();
  await settle(ctx);
});

step("the terminal's cluster lists {string} as connected", async (ctx: World, label: string) => {
  await settle(ctx);
  const cluster = ctx.host!.state.get("cluster") as TuiClusterState;
  const members = cluster.status?.clustered ? cluster.status.members : [];
  expect(members.find((member) => member.label === label)?.connected).toBe(true);
});

step("the terminal's cluster no longer lists {string}", async (ctx: World, label: string) => {
  await settle(ctx);
  const cluster = ctx.host!.state.get("cluster") as TuiClusterState;
  const members = cluster.status?.clustered ? cluster.status.members : [];
  expect(members.map((member) => member.label)).not.toContain(label);
});

/** The terminal's one client over this machine and another (clusterClient.ts), each a fake MC of its own. */
interface MergedWorld extends World {
  merged?: {
    readonly client: TuiClient;
    /** Each machine's fake MC, by the label the cluster gives it. */
    readonly machines: Map<string, ReturnType<typeof fakeClient>>;
    readonly projectId: string;
    shell: OrchestrationShellSnapshot | null;
  };
}

step(
  "this machine and {string} of its cluster each have a project with the id {string}",
  (ctx: MergedWorld, label: string, projectId: string) => {
    const machine = () =>
      fakeClient({ shellSnapshot: shell([], [{ ...project, id: projectId }] as never) });
    const here = machine();
    const there = machine();
    here.cluster.members = [member(label, true)];
    ctx.merged = {
      client: makeClusterClient(here.client, () => there.client),
      machines: new Map([
        ["This machine", here],
        [label, there],
      ]),
      projectId,
      shell: null,
    };
  },
);

step("the terminal follows the cluster's projects", async (ctx: MergedWorld) => {
  const merged = ctx.merged!;
  merged.client.subscribeShell((snapshot) => {
    merged.shell = snapshot;
  });
  for (const machine of merged.machines.values()) machine.connect();
  await merged.client.clusterStatus();
});

step("the project is listed once for each machine", (ctx: MergedWorld) => {
  const { machines, shell: listed } = ctx.merged!;
  expect(listed!.projects.map((listing) => listing.machine)).toEqual([...machines.keys()]);
  expect(new Set(listed!.projects.map((listing) => listing.id)).size).toBe(machines.size);
});

step(
  "a thread started in the project on {string} is started on {string}",
  async (ctx: MergedWorld, of: string, on: string) => {
    const { client, machines, projectId, shell: listed } = ctx.merged!;
    const started = () =>
      [...machines].flatMap(([label, machine]) =>
        machine.calls
          .filter((call) => call.method === "createThread")
          .map((call) => `${label} ${(call.args[0] as { projectId: string }).projectId}`),
      );
    const before = started();
    const listing = listed!.projects.find((candidate) => candidate.machine === of)!;
    await client.createThread({ projectId: listing.id } as Parameters<
      TuiClient["createThread"]
    >[0]);
    // The machine is asked by the id it knows the project by.
    expect(started().toSorted()).toEqual([...before, `${on} ${projectId}`].toSorted());
  },
);

step(
  "{string} of this machine's cluster has the thread {string}",
  (ctx: MergedWorld, label: string, title: string) => {
    const there = fakeClient({
      shellSnapshot: shell([
        {
          id: "remote-1",
          projectId: project.id,
          title,
          updatedAt: "2026-07-13T00:00:00.000Z",
          session: { status: "idle" },
          latestTurn: null,
        },
      ] as never),
    });
    const here = fakeClient({ shellSnapshot: shell() });
    here.cluster.members = [member(label, true)];
    ctx.merged = {
      client: makeClusterClient(here.client, () => there.client),
      machines: new Map([
        ["This machine", here],
        [label, there],
      ]),
      projectId: project.id,
      shell: null,
    };
  },
);

step(
  "the user opens the thread {string} from the terminal's list",
  (ctx: MergedWorld, title: string) => {
    const { client, shell: listed } = ctx.merged!;
    const row = listed!.threads.find((thread) => thread.title === title);
    expect(row).toBeDefined();
    client.subscribeThread(row!.id as never, () => {});
  },
);

step(
  "the terminal reads that thread from {string} and not from this machine",
  (ctx: MergedWorld, label: string) => {
    const { machines } = ctx.merged!;
    const reads = (machine: string) =>
      machines.get(machine)!.subscribedThreadIds.filter((id) => id === "remote-1").length;
    expect(reads(label)).toBe(1);
    expect(reads("This machine")).toBe(0);
  },
);

// --- Acting on a project of another machine, through the whole terminal ---

/** The terminal over this machine and one more, each with one project of the same id. */
interface TwoMachinesWorld extends World {
  there?: ReturnType<typeof fakeClient>;
}

const projectTitles = (machine: ReturnType<typeof fakeClient>) =>
  machine.latestShell().projects.map((entry) => entry.title);

const statusLine = (ctx: World) => ctx.host!.state.get("status") as { kind: string; text: string };

const workOn = (title: string) => `Work on ${title}`;

const twoMachines = async (
  ctx: TwoMachinesWorld,
  [here, label, theirs]: readonly [here: string, label: string, theirs: string],
  id: string,
  root: (title: string) => string,
  threadHere = false,
) => {
  const owned = (title: string) => ({ ...project, id, title, workspaceRoot: root(title) });
  const row = (threadId: string, title: string) => ({
    id: threadId,
    projectId: id,
    title: workOn(title),
    updatedAt: "2026-07-13T00:00:00.000Z",
    session: { status: "idle" },
    latestTurn: null,
  });
  const there = fakeClient({
    vcsStatus: vcsStatus({ hasPrimaryRemote: false, hasUpstream: false }),
    shellSnapshot: shell([row("remote-1", theirs)] as never, [owned(theirs)] as never),
  });
  ctx.there = there;
  const home = useClient(ctx, {
    shellSnapshot: shell(
      (threadHere ? [row("local-1", here)] : []) as never,
      [owned(here)] as never,
    ),
  });
  home.cluster.members = [member(label, true)];
  ctx.hostClient = makeClusterClient(home.client, () => there.client);
  await boot(ctx);
  home.connect();
  there.connect();
  await settle(ctx);
};

step(
  "this machine has the project {string} and {string} of its cluster the project {string}, both with the id {string}",
  (ctx: TwoMachinesWorld, here: string, label: string, theirs: string, id: string) =>
    twoMachines(ctx, [here, label, theirs], id, (title) => `/home/sam/${title}`),
);

step(
  "this machine has the project {string} and {string} of its cluster the project {string}, both at {string}",
  (ctx: TwoMachinesWorld, here: string, label: string, theirs: string, root: string) =>
    twoMachines(ctx, [here, label, theirs], "p1", () => root, true),
);

/** Open the other machine's thread, as its MC tells it. */
const openTheirs = async (ctx: TwoMachinesWorld, title: string) => {
  await selectThread(ctx, workOn(title));
  ctx.there!.emitThread({ ...thread(), id: "remote-1", title: workOn(title) } as never);
  await settle(ctx);
};

step(
  "the user renames {string} to {string} in the terminal",
  async (ctx: World, from: string, to: string) => {
    await chooseCommand(ctx, "Projects");
    await settle(ctx);
    await chooseRow(ctx, from);
    await chooseRow(ctx, "Name");
    await fillField(ctx, to);
    expect(statusLine(ctx)).toEqual({ kind: "success", text: `Project renamed to ${to}.` });
    ctx.host!.dispatch("section.close");
    await settle(ctx);
  },
);

step(
  "{string} has the project {string} and this machine still has {string}",
  (ctx: TwoMachinesWorld, _label: string, theirs: string, here: string) => {
    expect(projectTitles(ctx.there!)).toEqual([theirs]);
    expect(projectTitles(ctx.fake!)).toEqual([here]);
  },
);

const askToRemove = async (ctx: World, title: string) => {
  await chooseCommand(ctx, `Remove project ${title}…`);
  await settle(ctx);
  expect(select(ctx)).toMatchObject({
    open: true,
    title: `remove ${title}? its files on disk are kept`,
  });
};

step("the user removes {string} in the terminal", async (ctx: World, title: string) => {
  await askToRemove(ctx, title);
  await pick(ctx, `Remove ${title}`);
});

step(
  "{string} has no projects and this machine still has {string}",
  (ctx: TwoMachinesWorld, _label: string, here: string) => {
    expect(projectTitles(ctx.there!)).toEqual([]);
    expect(projectTitles(ctx.fake!)).toEqual([here]);
  },
);

step(
  "the pull request {int} of {string} is open",
  (ctx: TwoMachinesWorld, number: number, _title: string) => {
    openPullRequest({ fake: ctx.there! } as World, number);
    ctx.there!.server.pullRequestActions.viewerActions = ["close"];
  },
);

step(
  "the user closes the pull request {int} of {string} in the terminal",
  async (ctx: TwoMachinesWorld, number: number, title: string) => {
    await openTheirs(ctx, title);
    await chooseCommand(ctx, "Pull request actions…");
    await settle(ctx);
    await pick(ctx, `#${number} Add tax to the cart`);
    await pick(ctx, "Close");
    await settle(ctx);
  },
);

/** What a machine was asked about pull requests: the method and the project it was asked for. */
const pullRequestCalls = (machine: ReturnType<typeof fakeClient>) =>
  machine.calls.flatMap(({ method, args }) => {
    if (!/pullRequest/i.test(method)) return [];
    const about = args[0] as string | { readonly projectId: string };
    return [`${method} ${typeof about === "string" ? about : about.projectId}`];
  });

step(
  "{string} is asked to list, read and close it as its project {string}",
  (ctx: TwoMachinesWorld, _label: string, id: string) => {
    expect(new Set(pullRequestCalls(ctx.there!))).toEqual(
      new Set([`listPullRequests ${id}`, `pullRequestDetail ${id}`, `runPullRequestAction ${id}`]),
    );
    expect(ctx.there!.server.pullRequestActions.ran).toEqual([
      expect.objectContaining({ projectId: id, number: 42, action: "close" }),
    ]);
  },
);

step("this machine is asked about no pull request", (ctx: World) => {
  expect(pullRequestCalls(ctx.fake!)).toEqual([]);
});

step("the user is asked in the terminal whether to remove {string}", askToRemove);

/** The other machine leaves: its projects left the list; the question that was open still stands. */
const theyLeave = async (ctx: World) => {
  ctx.fake!.cluster.members = [];
  ctx.fake!.emitCluster();
  await settle(ctx);
  expect(sidebar(ctx).projects.map((entry) => entry.displayName)).toEqual(["site"]);
};

step(
  "{string} leaves the cluster and the user confirms",
  async (ctx: TwoMachinesWorld, _label: string) => {
    await theyLeave(ctx);
    await pick(ctx, "Remove shop");
  },
);

step("the terminal says {string} cannot be reached", async (ctx: World, label: string) => {
  const screen = await settle(ctx);
  expect(statusLine(ctx)).toEqual({
    kind: "error",
    text: `Failed to remove project: This project's MC cannot be reached: ${label} has left the cluster.`,
  });
  expect(screen).toContain("Failed to remove project");
});

step("this machine still has {string}", (ctx: World, title: string) => {
  expect(projectTitles(ctx.fake!)).toEqual([title]);
});

step(
  "the user is asked in the terminal how to publish {string}",
  async (ctx: TwoMachinesWorld, title: string) => {
    serveProviders({ fake: ctx.there! } as World);
    await openTheirs(ctx, title);
    await chooseCommand(ctx, "Publish repository…");
    await settle(ctx);
    await answer(ctx, `acme/${title}`);
    await pick(ctx, "Private");
    expect(select(ctx)).toMatchObject({ open: true, title: "remote protocol" });
  },
);

step(
  "{string} leaves the cluster and the user answers",
  async (ctx: TwoMachinesWorld, _label: string) => {
    await theyLeave(ctx);
    await pick(ctx, "SSH");
  },
);

step(
  "the terminal says publishing failed because {string} cannot be reached",
  (ctx: World, label: string) => {
    expect(statusLine(ctx)).toEqual({
      kind: "error",
      text: `Publish failed: This project's MC cannot be reached: ${label} has left the cluster.`,
    });
  },
);

const asked = (machine: ReturnType<typeof fakeClient>, method: string) =>
  machine.calls.filter((call) => call.method === method);

step("this machine publishes nothing", (ctx: World) => {
  expect(asked(ctx.fake!, "publishRepository")).toEqual([]);
});

const MATCH = {
  path: "src/cart.ts",
  lineNumber: 3,
  lineContent: "const total = 1",
  matchRanges: [{ start: 6, end: 11 }],
};

step(
  "the user searched the contents of {string} in the terminal",
  async (ctx: TwoMachinesWorld, title: string) => {
    ctx.fake!.settings.on("projects.searchContents", () => ({
      matches: [MATCH],
      truncated: false,
    }));
    await openTheirs(ctx, title);
    await chooseCommand(ctx, "Search project contents");
    await fillField(ctx, "total");
    await settle(ctx);
  },
);

step(
  "the user moves to the thread of {string} and opens the match",
  async (ctx: World, title: string) => {
    const row = sidebar(ctx).rows.findIndex(
      (entry) => entry.kind === "thread" && entry.thread.title === workOn(title),
    );
    const theirs = sidebar(ctx).rows.findIndex(
      (entry) => entry.kind === "thread" && entry.thread.title !== workOn(title),
    );
    // The key that moves between threads leaves the search open.
    ctx.host!.dispatch(row < theirs ? "thread.previous" : "thread.next");
    await settle(ctx);
    await chooseRow(ctx, MATCH.lineContent);
  },
);

step("the terminal says to open a thread of the searched project", (ctx: World) => {
  expect(statusLine(ctx)).toEqual({
    kind: "warning",
    text: "Open a thread of this project to read the file.",
  });
});

step("no file is read", (ctx: TwoMachinesWorld) => {
  expect(asked(ctx.fake!, "readFile")).toEqual([]);
  expect(asked(ctx.there!, "readFile")).toEqual([]);
});

interface AwayWorld extends TwoMachinesWorld {
  /** The offline machine's id in the cluster and its label. */
  away?: { readonly id: string; readonly label: string };
}

const AWAY_THREADS = ["Ship the api", "Tidy the docs"];
const UNREACHED = "Work on site";

step(
  "this machine is clustered with {string}, which is offline",
  (ctx: AwayWorld, label: string) => {
    const at = (title: string, id: string, status: string, more = {}) => ({
      id,
      projectId: "p1",
      title,
      updatedAt: "2026-07-13T00:00:00.000Z",
      session: { status },
      latestTurn: null,
      ...more,
    });
    const settledAt = "2026-07-13T00:00:00.000Z";
    const theirs = shell(
      [
        // Running when the machine went away: nothing says it still is.
        at(AWAY_THREADS[0]!, "away-1", "running"),
        at(AWAY_THREADS[1]!, "away-2", "idle", { settledOverride: "settled", settledAt }),
      ] as never,
      [{ ...project, title: "api", workspaceRoot: "/home/sam/api" }] as never,
    );
    ctx.away = member(label, false);
    ctx.there = fakeClient({ shellSnapshot: theirs });
    const home = useClient(ctx, {
      shellSnapshot: shell(
        [at(UNREACHED, "local-1", "idle")] as never,
        [{ ...project, title: "site", workspaceRoot: "/home/sam/site" }] as never,
      ),
    });
    home.cluster.members = [member(label, false)];
    home.cluster.heard = { [ctx.away.id]: theirs };
    ctx.hostClient = makeClusterClient(home.client, () => ctx.there!.client);
  },
);

step("the terminal starts", async (ctx: AwayWorld) => {
  await boot(ctx);
  ctx.fake!.connect();
  await settle(ctx);
});

/** The lines of `title`'s row as drawn, joined. */
const drawnRow = async (ctx: World, title: string) => {
  const lines = (await settle(ctx)).split("\n");
  return rowLineYs(ctx, title)
    .map((y) => lines[y]!)
    .join("\n");
};

step("the threads on {string} are listed as unavailable", async (ctx: AwayWorld, label: string) => {
  // The settled shelf is folded until the user opens it.
  await settle(ctx);
  const shelf = sidebar(ctx).rows.find(
    (row) => row.kind === "section" && row.section === "settled",
  );
  if (shelf?.kind === "section" && !shelf.expanded)
    ctx.host!.dispatch("sidebar.section.toggle", { section: "settled" });
  await settle(ctx);
  expect(listedTitles(ctx).toSorted()).toEqual([...AWAY_THREADS, UNREACHED].toSorted());
  for (const title of AWAY_THREADS) {
    expect(await drawnRow(ctx, title)).toContain("offline");
    const { x, y } = await textAt(ctx, title);
    expectColour((await cellAt(ctx, x, y)).span.fg, THEME.dim);
    expect(listedRow(ctx, title)!.thread).toMatchObject({ canSettle: false, canSnooze: false });
  }
  expect(await drawnRow(ctx, AWAY_THREADS[0]!)).toContain(label);
  expect(await drawnRow(ctx, UNREACHED)).not.toContain("offline");
  // Nothing on that machine is known to run.
  expect(sidebar(ctx).rows.some((row) => row.kind === "section" && row.section === "working")).toBe(
    false,
  );
  // Opened, it says why there is no conversation.
  await selectThread(ctx, AWAY_THREADS[0]!);
  const screen = await settle(ctx);
  expect(screen).toContain(`${label} is offline. The conversation shows once it is back.`);
  expect(screen).toMatch(new RegExp(`${label} is offline +│`));
  // Opening it is no failure.
  expect(statusLine(ctx).kind).not.toBe("error");
});

step("actions that need {string} are unavailable", async (ctx: AwayWorld, label: string) => {
  const there = ctx.there!;
  const [title] = AWAY_THREADS as [string];
  const menu = await openMenu(ctx, title);
  expect(menu.items.map((item) => item.label)).toEqual([
    "Copy path",
    "Copy thread",
    "Copy thread ID",
    "Copy thread link",
  ]);
  await chooseMenuItem(ctx, "Copy thread ID");
  expect(ctx.clipboard?.at(-1)).toBe("away-1");

  await pressKey(ctx, "Ctrl+K");
  await settle(ctx);
  const offered = palette(ctx).commands.map((command) => command.title);
  expect(offered).toContain("Copy thread link");
  for (const refused of ["Rename thread", "Delete thread", "Settle thread", "Stop session"])
    expect(offered).not.toContain(refused);
  await pressKey(ctx, "Escape");

  // What still reaches for it, such as a key the user bound, is told which machine is away.
  const { key } = listedRow(ctx, title)!;
  for (const action of ["rename", "delete", "settle", "snooze", "archive", "move", "stop"]) {
    ctx.host!.dispatch("status.dismiss");
    ctx.host!.dispatch(`thread.${action}`, { key });
    await settle(ctx);
    expect(statusText(ctx), action).toContain(`${label} is offline.`);
    expect(ctx.host!.state.get("overlay"), action).toBeNull();
  }
  const asked = (id: string) =>
    [...ctx.fake!.calls, ...there.calls].filter((call) => call.args[0] === id);
  expect(asked("away-1")).toEqual([]);

  // Back in reach it is the same row, and it can be asked again.
  ctx.fake!.cluster.members = [member(label, true)];
  ctx.fake!.emitCluster();
  there.connect();
  await settle(ctx);
  expect(listedTitles(ctx).toSorted()).toEqual([...AWAY_THREADS, UNREACHED].toSorted());
  await openWorking(ctx);
  expect(await drawnRow(ctx, title)).not.toContain("offline");
  await rename(ctx, title, "Ship the api v2");
  expect(asked("away-1").map((call) => [call.method, call.args[1]])).toEqual([
    ["renameThread", "Ship the api v2"],
  ]);
  expect(there.calls.map((call) => call.method)).toContain("renameThread");
});

// --- The machine of a thread, in its details (connections/environments.feature) ---

const REMOTE = "studio";

/** The MC of a machine ("" is this one) says what it runs on, and what else its config holds. */
const saysItRunsOn = (ctx: World, environmentId: string, machine: string, more = {}) => {
  const { settings } = ctx.fake!;
  const environment = { platform: { machine }, capabilities: {} };
  settings.configs.set(environmentId, { environment, ...more } as never);
  settings.emitConfig(environmentId);
};

step("a thread's project lives on one remote machine", async (ctx: TwoMachinesWorld) => {
  await twoMachines(ctx, ["site", REMOTE, "api"], "p1", (title) => `/home/sam/${title}`, true);
  saysItRunsOn(ctx, "", "desktop");
  saysItRunsOn(ctx, `env-${REMOTE}`, "laptop");
});

/** The lines of the open details, as drawn under their title. */
const detailLines = (ctx: World) =>
  contextMenu(ctx)!.rows.flatMap((row) => (row.kind === "item" ? [row.label.trim()] : []));

step("the user opens the thread details", async (ctx: World) => {
  // From the thread's menu; Escape is the way back.
  await openMenu(ctx, workOn("api"));
  await chooseMenuItem(ctx, "Thread details…");
  expect(detailLines(ctx)).toHaveLength(2);
  await pressKey(ctx, "Escape");
  await settle(ctx);
  expect(contextMenu(ctx)).toBeNull();
  // And from the palette, for the open thread.
  await selectThread(ctx, workOn("api"));
  await chooseCommand(ctx, "Thread details");
  await settle(ctx);
});

step("the panel shows that machine's name and icon", async (ctx: TwoMachinesWorld) => {
  expect(detailLines(ctx)).toEqual([`Details of ${workOn("api")}`, `Runs on ▱ ${REMOTE}`]);
  expect(await settle(ctx)).toContain(`Runs on ▱ ${REMOTE}`);
  await pressKey(ctx, "Escape");

  // The icon the user picked for the machine comes before the one of its hardware.
  saysItRunsOn(ctx, `env-${REMOTE}`, "laptop", { settings: { environmentIcon: "cloud" } });
  await chooseCommand(ctx, "Thread details");
  expect(await settle(ctx)).toContain(`Runs on ☁ ${REMOTE}`);
  await pressKey(ctx, "Escape");

  // A thread of this machine has no other to name.
  const menu = await openMenu(ctx, workOn("site"));
  expect(menu.items.map((item) => item.label)).not.toContain("Thread details…");
});
