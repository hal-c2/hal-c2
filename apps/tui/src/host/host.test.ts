import { describe, expect, it } from "bun:test";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import {
  fakeClient,
  project,
  projectTwo,
  shell,
  thread,
} from "../../features/support/fakeClient.ts";
import {
  buildTuiRuntime,
  makeTuiClient,
  type OrchestrationShellSnapshot,
  type TuiClient,
  type TuiRuntime,
} from "../connection.ts";
import { LEADER_ACTIONS } from "../keymap.ts";
import { REPORT_ANSWER_MS } from "./clientActivity.ts";
import { createHost } from "./host.ts";
import { memoryMutedThreads } from "./mutedThreads.ts";

const NOW = "2026-07-14T00:00:00.000Z";

function boot(columns = 140, options: Partial<Parameters<typeof createHost>[0]> = {}) {
  const fake = fakeClient();
  const logged: string[] = [];
  const host = createHost({
    client: fake.client,
    size: { columns, rows: 40 },
    log: (message) => logged.push(message),
    now: () => NOW,
    ...options,
  });
  return { ...fake, host, logged, get: (key: string) => host.state.get(key) as any };
}

describe("createHost", () => {
  it("says Connecting… until the first shell snapshot, then counts", () => {
    const { host, connect, get } = boot();
    expect(get("status")).toEqual({ kind: "busy", text: "Connecting…" });
    expect(get("page")).toEqual({ kind: "none" });
    connect();
    expect(get("status").text).toBe("1 project(s) · 1 thread(s)");
    expect(get("sidebar").activeThreadKey).toBe("local:t1");
    expect(get("page")).toMatchObject({ kind: "thread", title: "Thread one" });
    host.destroy();
  });

  it("opens the filter over the conversation only when the list cannot dock", () => {
    const wide = boot(140);
    wide.host.dispatch("sidebar.filter.focus");
    expect(wide.get("mode")).toBe("filter");
    expect(wide.get("layout")).toMatchObject({ sidebarVisible: true, sidebarAsMain: false });

    const narrow = boot(70);
    expect(narrow.get("layout")).toMatchObject({ sidebarVisible: false, mainWidth: 70 });
    narrow.host.dispatch("sidebar.filter.focus");
    expect(narrow.get("layout").sidebarAsMain).toBe(true);
    narrow.host.dispatch("sidebar.filter.cancel");
    expect(narrow.get("mode")).toBe("compose");
    expect(narrow.get("layout").sidebarAsMain).toBe(false);
  });

  it("filters the thread list and clears it on cancel", () => {
    const { host, emitShell, get } = boot();
    emitShell(
      shell([
        { id: "t1", projectId: "p1", title: "Fix login", updatedAt: NOW, session: null },
        { id: "t2", projectId: "p1", title: "Write docs", updatedAt: NOW, session: null },
      ] as unknown as OrchestrationShellSnapshot["threads"]),
    );
    host.dispatch("sidebar.filter.set", { query: "docs" });
    expect(get("sidebar").active.map((t: { title: string }) => t.title)).toEqual(["Write docs"]);
    host.dispatch("sidebar.filter.cancel");
    expect(get("sidebar").active).toHaveLength(2);
    expect(get("sidebar").filter).toBe("");
  });

  it("gives options without descriptions one row each, so every leader chord shows", () => {
    const { host, connect, get } = boot();
    connect();
    host.dispatch("leader.open");
    expect(get("mode")).toBe("leader");
    // Two rows an option would window the leader's chords to half the overlay on 40 rows.
    expect(get("select").rows).toHaveLength(LEADER_ACTIONS.length);
    host.destroy();
  });

  it("collapses the docked list and follows resizes", () => {
    const { host, get } = boot(140);
    host.dispatch("sidebar.toggle");
    expect(get("layout")).toMatchObject({ sidebarCollapsed: true, sidebarVisible: false });
    host.dispatch("sidebar.toggle");
    host.resize({ columns: 60, rows: 20 });
    expect(get("size")).toEqual({ columns: 60, rows: 20 });
    expect(get("layout").sidebarVisible).toBe(false);
  });

  it("lists settled plugin threads as the MC's setting says, whichever device changed it", async () => {
    const { host, connect, emitShell, settings, get } = boot();
    connect();
    const settled = { settledOverride: "settled", updatedAt: NOW, session: null, latestTurn: null };
    emitShell(
      shell([
        { id: "t1", projectId: "p1", title: "Fix login", ...settled },
        {
          id: "t2",
          projectId: "p1",
          title: "Review 1",
          ...settled,
          plugin: { id: "code-review", kind: "review", listed: true },
        },
      ] as unknown as OrchestrationShellSnapshot["threads"]),
    );
    await host.settled();
    expect(get("sidebar").settledTotal).toBe(1);

    // Another device turns it on; the MC pushes its settings to every client.
    settings.emitServerSettings({
      ...DEFAULT_SERVER_SETTINGS,
      sidebarShowSettledPluginThreads: true,
    });
    expect(get("sidebar").settledTotal).toBe(2);
    // A config read answers with the config the session connected with; it does not undo that.
    host.dispatch("providers.refresh");
    await host.settled();
    expect(get("sidebar").settledTotal).toBe(2);

    // Reconnected after it was turned off meanwhile: the new session's snapshot says so.
    settings.emitServerSettings({
      ...DEFAULT_SERVER_SETTINGS,
      sidebarShowSettledPluginThreads: false,
    });
    expect(get("sidebar").settledTotal).toBe(1);
    host.destroy();
  });

  it("does not redraw the timeline for the error of the thread it left", () => {
    const { host, connect, emitShell, emitThread, get } = boot();
    connect();
    const rows = shell([
      {
        id: "t1",
        projectId: "p1",
        title: "Thread one",
        updatedAt: NOW,
        session: { status: "error", lastError: "Rate limited" },
        latestTurn: null,
      },
      { id: "t2", projectId: "p1", title: "Thread two", updatedAt: NOW, session: null },
    ] as unknown as OrchestrationShellSnapshot["threads"]);
    emitShell(rows);
    // Thread two was read before, so opening it shows it at once.
    emitThread({ ...thread(), id: "t2", title: "Thread two" } as never);
    host.dispatch("thread.open", { key: "local:t1" });
    emitThread(thread());
    host.dispatch("thread.open", { key: "local:t2" });
    expect(get("page")).toMatchObject({ kind: "thread", title: "Thread two" });

    const drawn = get("timeline");
    emitShell(rows);
    expect(get("timeline")).toBe(drawn);
    host.destroy();
  });

  it("opens the thread a reply links to, and says when it is gone", async () => {
    const { host, connect, emitShell, emitThread, get } = boot();
    connect();
    const row = { updatedAt: NOW, session: null, latestTurn: null };
    emitShell(
      shell([
        { id: "t1", projectId: "p1", title: "Thread one", ...row },
        { id: "t2", projectId: "p1", title: "Write docs", ...row },
      ] as unknown as OrchestrationShellSnapshot["threads"]),
    );
    host.dispatch("thread.open", { key: "local:t1" });
    const reply = (id: string, text: string) => ({
      id,
      role: "assistant",
      text,
      createdAt: NOW,
      updatedAt: NOW,
      streaming: false,
      turnId: null,
    });
    emitThread({
      ...thread(),
      messages: [
        reply("m1", "See [Write docs](hal-c2://thread/env-other/t2)."),
        reply("m2", "And [Old work](hal-c2://thread/env-other/t9)."),
      ],
    } as never);
    const linked = (get("timeline").items as Array<{ lines: Array<any> }>)
      .flatMap((item) => item.lines)
      .filter((line) => line.action === "link.open");
    expect(linked.map((line) => line.payload.url)).toEqual([
      "hal-c2://thread/env-other/t2",
      "hal-c2://thread/env-other/t9",
    ]);

    host.dispatch("link.open", linked[1].payload);
    // The list may not have it yet, so its MC is asked, with the open thread left as it is.
    expect(get("status")).toEqual({ kind: "busy", text: "Looking for the thread…" });
    expect(get("page")).toMatchObject({ kind: "thread", title: "Thread one" });
    await host.settled();
    expect(get("status")).toEqual({ kind: "warning", text: "Thread no longer available." });
    expect(get("page")).toMatchObject({ kind: "thread", title: "Thread one" });

    host.dispatch("link.open", linked[0].payload);
    expect(get("sidebar").activeThreadKey).toBe("local:t2");
    host.destroy();
  });

  describe("a link to a thread the list does not have", () => {
    /** Reading "Thread one", the user follows a link whose MC has not answered yet. */
    const follow = (findThread?: TuiClient["findThread"]) => {
      const timers: Array<{ ms: number; run: () => void; cancelled: boolean }> = [];
      const answer = Promise.withResolvers<"open" | "archived" | "missing">();
      const started = boot(140, {
        after: (ms, run) => {
          const timer = { ms, run, cancelled: false };
          timers.push(timer);
          return () => void (timer.cancelled = true);
        },
      });
      const { host, connect, emitShell, emitThread, override, get } = started;
      override(
        "findThread",
        findThread ??
          ((_threadId, _environmentId, signal) =>
            new Promise((resolve, reject) => {
              answer.promise.then(resolve, reject);
              signal!.addEventListener("abort", () => reject(signal!.reason));
            })),
      );
      connect();
      const row = { updatedAt: NOW, session: null, latestTurn: null };
      emitShell(
        shell([
          { id: "t1", projectId: "p1", title: "Thread one", ...row },
          { id: "t2", projectId: "p1", title: "Thread two", ...row },
        ] as unknown as OrchestrationShellSnapshot["threads"]),
      );
      host.dispatch("thread.open", { key: "local:t1" });
      emitThread(thread());
      host.dispatch("link.open", { url: "hal-c2://thread/env-other/t9" });
      expect(get("status")).toEqual({ kind: "busy", text: "Looking for the thread…" });
      // The report of what the user looks at waits for its own answer.
      const waiting = () =>
        timers.filter((timer) => !timer.cancelled && timer.ms !== REPORT_ANSWER_MS);
      expect(waiting()).toHaveLength(1);
      return { ...started, answer, waiting };
    };

    it("ends when the MC does not answer, and a late answer moves nobody", async () => {
      const { host, get, answer, waiting } = follow();
      waiting()[0]!.run();
      await host.settled();
      const ended = {
        kind: "warning",
        text: "No answer about that thread. Open the link again to retry.",
      };
      expect(get("status")).toEqual(ended);
      expect(get("page")).toMatchObject({ kind: "thread", threadId: "t1" });

      answer.resolve("open");
      await host.settled();
      expect(get("status")).toEqual(ended);
      expect(get("page")).toMatchObject({ kind: "thread", threadId: "t1" });
      host.destroy();
    });

    describe("while the MC cannot be reached", () => {
      /** The real client with no MC to answer it; `until` waits for how many fibers it runs. */
      const offline = () => {
        const runtime = buildTuiRuntime({
          origin: "http://127.0.0.1:1",
          bearerToken: "fake-bearer",
          mintSocketUrl: () => Promise.reject(new Error("the MC cannot be reached")),
          logPath: NodePath.join(
            process.env.TMPDIR ?? NodeOS.tmpdir(),
            `tui-offline-${process.pid}.log`,
          ),
          environmentId: "env-other",
          orchestrationProtocolVersion: 3,
        });
        let running = 0;
        const waiters = new Set<() => void>();
        const changed = () => waiters.forEach((waiter) => waiter());
        const client = makeTuiClient({
          runFork: (effect: never) => {
            const fiber = runtime.runFork(effect);
            running += 1;
            fiber.addObserver(() => {
              running -= 1;
              changed();
            });
            changed();
            return fiber;
          },
          runSync: runtime.runSync,
          runPromise: runtime.runPromise,
          dispose: runtime.dispose,
        } as unknown as TuiRuntime);
        const until = (count: number) =>
          new Promise<void>((resolve) => {
            const waiter = () => {
              if (running !== count) return;
              waiters.delete(waiter);
              resolve();
            };
            waiters.add(waiter);
            waiter();
          });
        return { client, until };
      };

      it.each([
        ["time runs out", (started: ReturnType<typeof follow>) => started.waiting()[0]!.run()],
        [
          "the user opens another thread",
          (started: ReturnType<typeof follow>) =>
            started.host.dispatch("thread.open", { key: "local:t2" }),
        ],
      ])("leaves nothing listening for it when %s", async (_how, giveUp) => {
        const { client, until } = offline();
        const started = follow(client.findThread);
        // The thread itself, kept warm for the next look, and the look at it.
        await until(2);
        giveUp(started);
        await until(1);
        await started.host.settled();
        expect(started.get("status").text).not.toBe("Looking for the thread…");
        started.host.destroy();
        await client.dispose();
      });
    });

    it("ends the same when asking fails", async () => {
      const { host, get, answer, waiting } = follow();
      answer.reject(new Error("socket closed"));
      await host.settled();
      expect(get("status").text).toBe("No answer about that thread. Open the link again to retry.");
      expect(waiting()).toEqual([]);
      host.destroy();
    });

    it("is not looked for any more once the user opens another thread", async () => {
      const { host, get, answer, waiting } = follow();
      host.dispatch("thread.open", { key: "local:t2" });
      expect(get("status")).toEqual({ kind: "info", text: "1 project(s) · 2 thread(s)" });
      expect(waiting()).toEqual([]);
      answer.resolve("open");
      await host.settled();
      expect(get("page")).toMatchObject({ kind: "thread", threadId: "t2" });
      host.destroy();
    });

    it("stays looked for while the list changes around the open thread", async () => {
      const { host, get, answer, emitShell, latestShell } = follow();
      emitShell({ ...latestShell(), threads: [...latestShell().threads] });
      answer.resolve("missing");
      await host.settled();
      expect(get("status").text).toBe("Thread no longer available.");
      host.destroy();
    });

    it("leaves a new thread's draft begun meanwhile as it is", async () => {
      const { host, get, answer } = follow();
      host.dispatch("thread.new");
      host.dispatch("composer.text.set", { text: "Add tax to the cart" });
      expect(get("page")).toMatchObject({ kind: "draft" });
      answer.resolve("open");
      await host.settled();
      expect(get("page")).toMatchObject({ kind: "draft" });
      expect(get("composer").text).toBe("Add tax to the cart");
      expect(get("status").text).not.toBe("Looking for the thread…");
      host.destroy();
    });
  });

  // The palette leaves the mode at "compose" when it closes, over a diff still open.
  it("gives the pane a diff took back when the palette shows the agents panel", () => {
    const { host, connect, emitThread, get } = boot();
    connect();
    host.dispatch("thread.open", { key: "local:t1" });
    emitThread(thread());
    host.dispatch("diff.open", { turnCount: null });
    expect(get("mode")).toBe("diff");
    host.dispatch("palette.open");
    host.dispatch("palette.close");
    expect(get("mode")).toBe("diff");
    host.dispatch("agents.show");
    expect(get("diff").open).toBe(false);
    expect(get("layout").rightPanel).toMatchObject({ kind: "agents", visible: true });
    expect(get("mode")).toBe("agents");
    host.destroy();
  });

  it("logs an unknown action once", () => {
    const { host, logged } = boot();
    host.dispatch("nope");
    host.dispatch("nope");
    expect(logged).toEqual(['hal-c2 tui: unknown shell action "nope"']);
  });

  describe("a new thread's draft moved to another project", () => {
    const refs = (names: string[]) =>
      ({
        refs: names.map((name, i) => ({
          name,
          current: i === 0,
          isDefault: i === 0,
          worktreePath: null,
        })),
        isRepo: true,
        hasPrimaryRemote: true,
        nextCursor: null,
        totalCount: names.length,
      }) as never;

    it("ignores the old project's branches when they land after the move", async () => {
      let releaseOld!: () => void;
      const fake = fakeClient({
        shellSnapshot: shell(undefined, [
          { id: "p1", title: "Project one", workspaceRoot: "/workspace/project-one" },
          projectTwo,
        ] as never),
        listRefs: (async (cwd: string) => {
          if (cwd === "/workspace/project-one") {
            await new Promise<void>((resolve) => (releaseOld = resolve));
            return refs(["old-only"]);
          }
          return refs(["main", "feature"]);
        }) as never,
      });
      const host = createHost({
        client: fake.client,
        size: { columns: 140, rows: 40 },
        log: () => {},
        now: () => NOW,
      });
      fake.connect();
      host.dispatch("thread.new", { projectKey: "local:p1" });
      host.dispatch("composer.projectPicker.toggle");
      host.dispatch("select.choose", { index: 1 });
      releaseOld();
      // Both projects' branch loads, the old one released last.
      await host.idle();
      const draft = host.state.get("newThread") as any;
      expect(draft.branch).toBe("main");
      expect(JSON.stringify(draft)).not.toContain("old-only");
      host.destroy();
    });

    // The project's hal-c2.json asks for a worktree; the project's folder turns out not to be
    // a Git repository only after that (the file's read is held back until the refs answer).
    // Both defaults inherit, so the file is read at all: a plain folder cannot hold a worktree.
    it("keeps a plain folder's draft in the folder when hal-c2.json asks for a worktree", async () => {
      let releaseFile!: () => void;
      const fake = fakeClient({
        getServerConfig: async () =>
          ({
            settings: { ...DEFAULT_SERVER_SETTINGS, defaultThreadEnvMode: undefined },
          }) as never,
        listRefs: async () =>
          ({
            refs: [],
            isRepo: false,
            hasPrimaryRemote: false,
            nextCursor: null,
            totalCount: 0,
          }) as never,
        readFile: async (_cwd, path) => {
          if (path !== "hal-c2.json") return null;
          await new Promise<void>((resolve) => (releaseFile = resolve));
          return { contents: JSON.stringify({ defaultThreadEnvMode: "worktree" }) } as never;
        },
      });
      const host = createHost({
        client: fake.client,
        size: { columns: 140, rows: 40 },
        log: () => {},
        now: () => NOW,
      });
      fake.connect();
      await host.idle();
      host.dispatch("thread.new", { projectKey: "local:p1" });
      // A macrotask turn runs every promise already settled: the refs are applied, and only then
      // does the file arrive.
      await new Promise<void>((resolve) => setImmediate(resolve));
      expect(host.state.get("newThread")).toMatchObject({ plainFolder: true });
      releaseFile();
      await host.idle();
      expect(host.state.get("newThread")).toMatchObject({
        plainFolder: true,
        workspaceMode: "current",
        worktreePath: null,
      });
      host.destroy();
    });

    it("moves the draft that is open when a new thread is asked for in another project", async () => {
      const fake = fakeClient({
        shellSnapshot: shell(undefined, [
          { id: "p1", title: "Project one", workspaceRoot: "/workspace/project-one" },
          projectTwo,
        ] as never),
      });
      const host = createHost({
        client: fake.client,
        size: { columns: 140, rows: 40 },
        log: () => {},
        now: () => NOW,
      });
      fake.connect();
      host.dispatch("thread.new", { projectKey: "local:p1" });
      host.dispatch("composer.text.set", { text: "Half a thought" });
      host.dispatch("palette.open");
      host.dispatch("palette.query.set", { query: `new thread in ${projectTwo.title}` });
      host.dispatch("palette.run");
      await host.idle();
      expect(host.state.get("newThread")).toMatchObject({ projectName: projectTwo.title });
      expect(host.state.get("composer")).toMatchObject({ text: "Half a thought" });
      host.destroy();
    });

    it("puts the highlight back on the current project when the search is cleared", () => {
      const fake = fakeClient({
        shellSnapshot: shell(undefined, [
          { id: "p1", title: "Project one", workspaceRoot: "/workspace/project-one" },
          projectTwo,
        ] as never),
      });
      const host = createHost({
        client: fake.client,
        size: { columns: 140, rows: 40 },
        log: () => {},
        now: () => NOW,
      });
      fake.connect();
      host.dispatch("thread.new", { projectKey: "local:p2" });
      host.dispatch("composer.projectPicker.toggle");
      expect((host.state.get("select") as any).index).toBe(1);
      host.dispatch("select.query.set", { query: "one" });
      expect((host.state.get("select") as any).index).toBe(0);
      host.dispatch("select.query.set", { query: "" });
      expect((host.state.get("select") as any).index).toBe(1);
      host.destroy();
    });
  });
});

// The model picker shows its search field once it has models to search, and keeps it
// while a search finds none (clearing the query needs the field).
describe("model picker search field", () => {
  /** A macrotask turn runs every promise already settled. */
  const settle = () => new Promise<void>((resolve) => setImmediate(resolve));
  const open = async (listModels: () => Promise<unknown>) => {
    const fake = fakeClient({ detail: thread() });
    fake.override("listModels", listModels as never);
    const host = createHost({
      client: fake.client,
      size: { columns: 140, rows: 40 },
      log: () => {},
      now: () => NOW,
    });
    fake.connect();
    await settle();
    host.dispatch("composer.modelPicker.toggle");
    return { host, select: () => host.state.get("select") as any };
  };

  it("is not searchable while the models load", async () => {
    const { host, select } = await open(() => new Promise(() => {}));
    expect(select()).toMatchObject({ kind: "model", status: "loading", searchable: false });
    host.destroy();
  });

  it("is not searchable when listing the models failed", async () => {
    const { host, select } = await open(() => Promise.reject(new Error("offline")));
    await settle();
    expect(select()).toMatchObject({ kind: "model", status: "error", searchable: false });
    host.destroy();
  });

  it("is not searchable when there are no models", async () => {
    const { host, select } = await open(async () => []);
    await settle();
    expect(select()).toMatchObject({ kind: "model", status: "empty", searchable: false });
    host.destroy();
  });

  it("stays searchable when a search finds nothing", async () => {
    const { host, select } = await open(async () => [
      {
        instanceId: "codex",
        model: "gpt-5",
        label: "GPT-5",
        providerLabel: "Codex",
        capabilities: null,
      },
    ]);
    await settle();
    expect(select()).toMatchObject({ status: "ready", searchable: true });
    host.dispatch("select.query.set", { query: "zzz" });
    expect(select()).toMatchObject({ status: "empty", query: "zzz", searchable: true });
    host.dispatch("select.query.set", { query: "" });
    expect(select()).toMatchObject({ status: "ready", query: "", searchable: true });
    host.destroy();
  });
});

// features/settings/agent-sandbox.feature: the composer says when the thread's
// project runs its agents in the sandbox, as the MC that owns the project names it
// on its row, and follows it back off.
describe("sandboxed composer", () => {
  const withSandbox = (agentSandbox: unknown) =>
    shell(undefined, [{ ...project, agentSandbox }] as never);

  it("names the sandbox while the project's row has it on, and drops it when it is turned off", async () => {
    const { host, connect, emitShell, get } = boot();
    connect();
    emitShell(withSandbox({ on: true, driver: "bubblewrap" }));
    await host.idle();
    expect(get("composer")).toMatchObject({
      sandboxed: true,
      sandboxReason: "",
      sandboxTier: "os",
    });

    emitShell(withSandbox({ on: false }));
    expect(get("composer")).toMatchObject({ sandboxed: false, sandboxTier: "off" });
    host.destroy();
  });

  // A project on another MC of the cluster: this MC's own settings leave it off.
  it("follows the MC that owns the project, not the settings here", async () => {
    const { host, connect, emitShell, settings, get } = boot();
    connect();
    settings.emitServerSettings({ ...DEFAULT_SERVER_SETTINGS, agentSandbox: "off" });
    emitShell(
      withSandbox({ on: true, reason: "The agent sandbox needs socat, which this machine lacks." }),
    );
    await host.idle();
    expect(get("composer")).toMatchObject({
      sandboxed: true,
      sandboxReason: "The agent sandbox needs socat, which this machine lacks.",
    });
    host.destroy();
  });

  it("names the microVM tier from the owning MC", async () => {
    const { host, connect, emitShell, get } = boot();
    connect();
    emitShell(withSandbox({ on: true, tier: "microvm", driver: "microvm" }));
    await host.idle();
    expect(get("composer")).toMatchObject({ sandboxed: true, sandboxTier: "microvm" });
    host.destroy();
  });

  it("is quiet for a project that has not turned it on", async () => {
    const { host, connect, get } = boot();
    connect();
    await host.idle();
    expect(get("composer").sandboxed).toBe(false);
    host.destroy();
  });
});

describe("removing a machine from the cluster", () => {
  it("forgets which of its project sections were open, once the MC has removed it", async () => {
    const sections = memoryMutedThreads(["env2:p1", "env3:p1"]);
    const { host, connect, override } = boot(140, { projectSections: sections });
    connect();
    await host.idle();
    override("clusterRemove", async () => {
      throw new Error("The machine could not be reached.");
    });
    host.dispatch("cluster.remove", { id: "env2" });
    await host.idle();
    expect(sections.load()).toEqual(["env2:p1", "env3:p1"]);
    override("clusterRemove", async () => ({ clustered: true, members: [] }) as never);
    host.dispatch("cluster.remove", { id: "env2" });
    await host.idle();
    expect(sections.load()).toEqual(["env3:p1"]);
    host.destroy();
  });
});

describe("switching a machine of the cluster off", () => {
  const member = (off?: boolean) => ({
    id: "env2",
    label: "server",
    addresses: [],
    connected: true,
    ...(off === undefined ? {} : { off }),
  });
  const offered = (get: ReturnType<typeof boot>["get"]) =>
    (get("palette").commands as Array<{ title: string }>)
      .map(({ title }) => title)
      .filter((title) => title.startsWith("Switch server"));

  it("offers the way there and back, and says why it failed", async () => {
    const { host, connect, get, cluster, override } = boot();
    cluster.members = [member(false)];
    connect();
    await host.idle();
    host.dispatch("palette.open");
    expect(offered(get)).toEqual(["Switch server off"]);
    host.dispatch("cluster.switch", { id: "env2", on: false });
    await host.idle();
    expect(get("status").text).toBe("Switched server off.");
    expect(offered(get)).toEqual(["Switch server on"]);
    override("clusterSwitch", async () => {
      throw new Error("The machine could not be reached.");
    });
    host.dispatch("cluster.switch", { id: "env2", on: true });
    await host.idle();
    expect(get("status")).toMatchObject({
      kind: "error",
      text: "Switch on failed: The machine could not be reached.",
    });
    expect(offered(get)).toEqual(["Switch server on"]);
    host.destroy();
  });

  it("offers nothing where the MC is from before it", async () => {
    const { host, connect, get, cluster } = boot();
    cluster.members = [member()];
    connect();
    await host.idle();
    host.dispatch("palette.open");
    expect(offered(get)).toEqual([]);
    host.destroy();
  });

  it("keeps the machine on while a new thread is being written there", async () => {
    const { host, connect, emitShell, get, cluster, calls } = boot();
    cluster.members = [member(false)];
    connect();
    const there = {
      ...project,
      id: "env2:p1",
      title: "shop",
      machine: "server",
      machineId: "env2",
    };
    emitShell(
      Object.assign(shell([], [there] as never), {
        machines: [
          { id: "env1", label: "laptop", online: true },
          { id: "env2", label: "server", online: true },
        ],
      }),
    );
    await host.idle();
    host.dispatch("thread.new", { projectKey: "local:env2:p1" });
    host.dispatch("composer.text.set", { text: "half a thought" });
    host.dispatch("cluster.switch", { id: "env2", on: false });
    await host.idle();
    expect(calls.filter(({ method }) => method === "clusterSwitch")).toEqual([]);
    expect(get("status").text).toBe("Send or close the new thread you are writing there first.");
    host.destroy();
  });
});

describe("command palette titles", () => {
  it("uses the desktop/mobile titles for shared actions and keeps keyword search working", () => {
    const { host, connect, get } = boot();
    connect();
    host.dispatch("palette.open");
    const titles = (get("palette").commands as Array<{ title: string }>).map(
      (command) => command.title,
    );
    expect(titles).toEqual(
      expect.arrayContaining([
        "Open settings",
        "Open usage",
        "Open flows",
        "Open archived threads",
        "Change theme",
        "Open Space",
        "Edit a project file as a page",
        "Scan project for Space files",
        "Project settings",
        "Scheduled Tasks",
        "Source Control",
        "Storage",
      ]),
    );

    host.dispatch("palette.query.set", { query: "spaces" });
    expect((get("palette").commands as Array<{ title: string }>).map((c) => c.title)).toContain(
      "Open Space",
    );

    host.dispatch("palette.query.set", { query: "colour" });
    expect((get("palette").commands as Array<{ title: string }>).map((c) => c.title)).toContain(
      "Change theme",
    );
    host.destroy();
  });
});

// features/timeline/scrolling-and-links.feature, "The user cites part of a reply": a quote
// is a chip on the prompt that can be taken off, and its comment cleared.
describe("quotes in the prompt", () => {
  const quoted = async () => {
    const booted = boot();
    booted.connect();
    booted.emitThread({
      ...thread(),
      messages: [
        { id: "m1", role: "assistant", text: "First. Second.", turnId: null, streaming: false },
      ],
    } as never);
    await booted.host.idle();
    booted.host.dispatch("reply.cite");
    booted.host.dispatch("select.choose", { index: 0 });
    booted.host.dispatch("select.choose", { index: 0 });
    await booted.host.settled();
    return booted;
  };
  const chips = (get: (key: string) => any) => get("composer").citations;

  it("takes a chip off by its id and leaves the others", async () => {
    const { host, get } = await quoted();
    host.dispatch("reply.cite");
    host.dispatch("select.choose", { index: 0 });
    host.dispatch("select.choose", { index: 1 });
    await host.settled();
    const [first, second] = chips(get);
    expect(chips(get)).toHaveLength(2);
    host.dispatch("composer.citation.remove", { id: first.id });
    expect(chips(get).map((chip: { id: string }) => chip.id)).toEqual([second.id]);
    host.destroy();
  });

  it("comments on and removes the last quote from the palette, with no id", async () => {
    const { host, get } = await quoted();
    host.dispatch("citation.comment");
    host.dispatch("ask.submit", { text: "Why?" });
    expect(chips(get)[0]).toMatchObject({ commented: true });
    host.dispatch("composer.citation.remove");
    expect(chips(get)).toHaveLength(0);
    host.destroy();
  });

  it("clears the comment of a quote with an empty one", async () => {
    const { host, get } = await quoted();
    const [chip] = chips(get);
    host.dispatch("citation.comment", { id: chip.id });
    host.dispatch("ask.submit", { text: "Is this rounded?" });
    expect(chips(get)[0]).toMatchObject({ id: chip.id, commented: true });
    host.dispatch("citation.comment", { id: chip.id });
    host.dispatch("ask.submit", { text: "" });
    expect(chips(get)[0]).toMatchObject({ id: chip.id, commented: false });
    host.destroy();
  });
});
