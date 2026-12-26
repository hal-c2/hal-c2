import { describe, expect, it } from "bun:test";

import type { ClusterStatus } from "@hal-c2/contracts";

import { makeClusterClient } from "./clusterClient.ts";
import type { OrchestrationShellSnapshot, TuiClient, TuiConnectionPhase } from "./connection.ts";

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
  const calls: string[] = [];
  const threadSubs = new Set<string>();
  const onThreads = new Map<string, (thread: Row) => void>();
  const local = { here: true };
  const client = {
    subscribeShell: (callback: typeof onShell) => {
      onShell = callback;
      return () => {
        onShell = null;
      };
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
    interrupt: (threadId: string) => {
      calls.push(`interrupt ${threadId}`);
      return Promise.resolve();
    },
    getServerConfig: () => {
      calls.push("getServerConfig");
      return Promise.resolve({ availableEditors: [] });
    },
    listRefs: (cwd: string) => {
      calls.push(`listRefs ${cwd}`);
      return Promise.resolve([]);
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
    pushShell: (snapshot: OrchestrationShellSnapshot) => onShell?.(snapshot),
    pushThread: (thread: Row) => onThreads.get(thread.id)?.(thread),
    connected: () => onPhase?.("connected" as TuiConnectionPhase),
  };
}

const member = (id: string, label: string, connected: boolean) => ({
  id,
  label,
  addresses: [],
  connected,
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

    expect(desktop.calls).toEqual(["interrupt beta"]);
    expect(laptop.calls).toEqual(["interrupt alpha"]);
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
    ]);
    expect(laptop.calls).toEqual(["listRefs /src/shop"]);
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

  it("Given a member that left the cluster, when the cluster is read again, then its rows and its client go", async () => {
    const { laptop, desktop, client, last, setStatus } = await clustered();
    laptop.pushShell(shell([], [{ id: "alpha" }]));
    desktop.pushShell(shell([], [{ id: "beta" }]));

    setStatus(cluster([member("env-server", "server", false)]));
    await client.clusterStatus();

    expect(rows(last())).toEqual(["alpha@laptop"]);
    expect(desktop.calls).toEqual(["dispose"]);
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
});
