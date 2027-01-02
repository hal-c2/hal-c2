import { describe, expect, it } from "bun:test";

import type {
  OrchestrationShellSnapshot,
  OrchestrationThread,
  TuiClient,
  TuiThreadPage,
} from "./connection.ts";
import { memoryProjectFilter } from "./host/projectFilterSetting.ts";
import { memoryProjectFolders } from "./host/projectFoldersSetting.ts";
import { SIDEBAR_SETTLED_SECTION_ID } from "./sidebar.logic.ts";
import { createStore, outcomeLines, saidFor } from "./store.ts";

/** A fake TuiClient that captures the shell/thread callbacks so the test can drive them. */
function fakeClient() {
  let onShell: ((s: OrchestrationShellSnapshot) => void) | null = null;
  let onThread: ((thread: OrchestrationThread, page: TuiThreadPage | null) => void) | null = null;
  const threadSubs: string[] = [];
  const client = {
    subscribeShell: (cb: (s: OrchestrationShellSnapshot) => void) => {
      onShell = cb;
      return () => {};
    },
    subscribeThread: (threadId: string, callback: typeof onThread) => {
      threadSubs.push(threadId);
      onThread = callback;
      return () => {
        onThread = null;
      };
    },
    peekThread: () => null as OrchestrationThread | null,
    subscribeVcsStatus: () => () => {},
    runGitStackedAction: () => Promise.resolve(),
    runGitPull: () => Promise.resolve(),
    searchMessages: () => Promise.resolve({ matches: [], unasked: [] }),
  } as unknown as TuiClient;
  return {
    client,
    pushShell: (s: OrchestrationShellSnapshot) => onShell?.(s),
    pushThread: (thread: OrchestrationThread, page: TuiThreadPage | null) =>
      onThread?.(thread, page),
    threadSubs,
  };
}

const shell = (
  projects: ReadonlyArray<{ id: string; title: string }>,
  threads: ReadonlyArray<{
    id: string;
    projectId: string;
    updatedAt: string;
    title?: string;
    archivedAt?: string;
    lineage?: object;
  }>,
): OrchestrationShellSnapshot => ({ projects, threads }) as unknown as OrchestrationShellSnapshot;

const oneProjectTwoThreads = shell(
  [{ id: "p1", title: "P1" }],
  [
    { id: "t1", projectId: "p1", updatedAt: "2020-01-02T00:00:00.000Z" },
    { id: "t2", projectId: "p1", updatedAt: "2020-01-01T00:00:00.000Z" },
  ],
);

describe("createStore", () => {
  it("Given a shell snapshot, when pushed, then it populates state and a project-count status", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    const state = store.getState();
    expect(state.shell).not.toBeNull();
    expect(state.status).toBe("1 project(s) · 2 thread(s)");
  });

  it("Given archived threads and a subagent's, when pushed, then the status counts the threads the sidebar lists", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    const own = { projectId: "p1", updatedAt: "2020-01-01T00:00:00.000Z" };
    const lineage = { rootThreadId: "t1", parentThreadId: "t1" };
    f.pushShell(
      shell(
        [{ id: "p1", title: "One" }],
        [
          { ...own, id: "t1" },
          { ...own, id: "gone", archivedAt: "2020-01-02T00:00:00.000Z" },
          { ...own, id: "sub", lineage: { ...lineage, relationshipToParent: "subagent" } },
          { ...own, id: "fork", lineage: { ...lineage, relationshipToParent: "fork" } },
        ],
      ),
    );
    expect(store.getState().status).toBe("1 project(s) · 2 thread(s)");
  });

  it("Given a project filter, when it changes, then the status counts the projects it lists, unless something else was said", () => {
    const f = fakeClient();
    const store = createStore(f.client, { projectFilter: memoryProjectFilter(["p1"]) });
    store.start();
    const twoProjects = shell(
      [
        { id: "p1", title: "One" },
        { id: "p2", title: "Two" },
      ],
      [
        { id: "t1", projectId: "p1", updatedAt: "2020-01-03T00:00:00.000Z" },
        { id: "t2", projectId: "p2", updatedAt: "2020-01-02T00:00:00.000Z" },
        { id: "t3", projectId: "p2", updatedAt: "2020-01-01T00:00:00.000Z" },
      ],
    );
    f.pushShell(twoProjects);
    expect(store.getState().status).toBe("1 project(s) · 1 thread(s)");
    store.setProjectScope(["p2"]);
    expect(store.getState().status).toBe("1 project(s) · 2 thread(s)");
    store.setProjectScope([]);
    expect(store.getState().status).toBe("2 project(s) · 3 thread(s)");
    store.setStatus("Archived One", "success");
    store.setProjectScope(["p1"]);
    expect(store.getState()).toMatchObject({ status: "Archived One", statusKind: "success" });
  });

  it("Given a shell snapshot, when it arrives, then the flat list selects the first thread", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t1" });
  });

  it("keeps a thread just made open until the list has it, then treats it like any other", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    store.openMade("t-new");
    f.pushShell(oneProjectTwoThreads);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t-new" });
    f.pushShell(
      shell(
        [{ id: "p1", title: "P1" }],
        [{ id: "t-new", projectId: "p1", updatedAt: "2020-01-03T00:00:00.000Z" }],
      ),
    );
    f.pushShell(oneProjectTwoThreads);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t1" });
  });

  it("says whether a list update or the user moved the selection", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(shell([{ id: "p1", title: "P1" }], []));
    expect(store.getState().selection).toEqual({ kind: "project", id: "p1" });
    f.pushShell(oneProjectTwoThreads);
    expect(store.getState()).toMatchObject({
      selection: { kind: "thread" },
      movedByList: true,
    });
    store.select({ kind: "thread", id: "t2" });
    expect(store.getState().movedByList).toBe(false);
  });

  it("tracks older-page availability from the selected thread subscription", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    f.pushThread({ id: "t1" } as unknown as OrchestrationThread, {
      hasMore: true,
      loadingOlder: false,
    });

    expect(store.getState().threadPage).toEqual({
      hasMore: true,
      loadingOlder: false,
    });
  });

  it("Given a project filter, when selected, then it scopes the flat list", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    store.setProjectScope(["p1"]);
    expect(store.getState().projectScopeIds).toEqual(["p1"]);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t1" });
  });

  it("Given a filter of several projects, when one is deleted, then the others still filter", () => {
    const f = fakeClient();
    const store = createStore(f.client, { projectFilter: memoryProjectFilter(["p1", "p2"]) });
    store.start();
    const p1 = { id: "p1", title: "P1" };
    const p2 = { id: "p2", title: "P2" };
    // A saved filter waits for a project whose machine reports later.
    f.pushShell(shell([p1], []));
    expect(store.getState().projectScopeIds).toEqual(["p1"]);
    f.pushShell(shell([p1, p2], []));
    expect(store.getState().projectScopeIds).toEqual(["p1", "p2"]);
    f.pushShell(shell([p2], []));
    expect(store.getState().projectScopeIds).toEqual(["p2"]);
    f.pushShell(shell([], []));
    expect(store.getState().projectScopeIds).toEqual([]);
  });

  it("Given a filter, when the user follows a thread into another project, then it is shown", () => {
    const projectFilter = memoryProjectFilter();
    const store = createStore(fakeClient().client, { projectFilter });
    const followed = (scope: string[], projectId: string) => {
      store.setProjectScope(scope);
      store.followProject(projectId);
      expect(projectFilter.load()).toEqual(store.getState().projectScopeIds);
      return store.getState().projectScopeIds;
    };
    expect(followed([], "p3")).toEqual([]);
    expect(followed(["p1"], "p3")).toEqual(["p3"]);
    expect(followed(["p1", "p2"], "p2")).toEqual(["p1", "p2"]);
    expect(followed(["p1", "p2"], "p3")).toEqual(["p1", "p2", "p3"]);
  });

  it("Given a flat list, when moving the selection down, then it selects the next thread", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    store.setProjectScope(["p1"]);
    store.moveSelection(1);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t2" });
    expect(f.threadSubs).toContain("t2");
  });

  it("Given an expanded project, when jumping to thread index 2, then it selects the second visible thread", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    store.setProjectScope(["p1"]);
    store.selectThreadByIndex(2);
    // threads sorted by updatedAt desc → [t1, t2]; index 2 is t2.
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t2" });
  });

  it("Given a selected thread, when moving the thread selection, then it skips to the adjacent thread", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    store.setProjectScope(["p1"]);
    store.selectThreadByIndex(1);
    store.moveThreadSelection(1);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t2" });
    store.moveThreadSelection(-1);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t1" });
  });

  it("Given no thread is selected, when moving thread selection forward, then it steps into the first thread", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(oneProjectTwoThreads);
    store.select({ kind: "project", id: "p1" });
    store.moveThreadSelection(1);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t1" });
  });

  it("Given setStatus, then the status text updates", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.setStatus("Reply sent.");
    expect(store.getState().status).toBe("Reply sent.");
  });

  it("Given setStatus with a kind, then the status tone is recorded", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.setStatus("send failed", "error");
    expect(store.getState().statusKind).toBe("error");
  });

  it("Given a thread is selected, when a filter hides it, then the selection re-validates onto a remaining match", () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(
      shell(
        [{ id: "p1", title: "P1" }],
        [
          { id: "t1", projectId: "p1", updatedAt: "2020-01-02T00:00:00.000Z", title: "login" },
          { id: "t2", projectId: "p1", updatedAt: "2020-01-01T00:00:00.000Z", title: "theme" },
        ],
      ),
    );
    store.setProjectScope(["p1"]);
    store.select({ kind: "thread", id: "t1" });
    store.setFilter("theme");
    expect(store.getState().filter).toBe("theme");
    // t1 ("login") is filtered out, so the selection lands on the remaining match t2.
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t2" });
  });
});

describe("git actions of two checkouts", () => {
  const two = (over: Partial<TuiClient>) => {
    const f = fakeClient();
    const store = createStore(Object.assign(f.client, over));
    store.start();
    f.pushShell(oneProjectTwoThreads);
    const open = (id: string) => {
      store.select({ kind: "thread", id });
      f.pushThread({ id, projectId: "p1", worktreePath: `/w/${id}` } as never, null);
    };
    const git = () => {
      const { gitBusy, gitLog, status } = store.getState();
      return [gitBusy, gitLog.map((line) => line.text), status];
    };
    return { store, open, git };
  };

  it("Given a push that fails while another checkout is open, then only its own checkout says so", async () => {
    let fail: (error: Error) => void = () => {};
    const { store, open, git } = two({
      runGitStackedAction: () => new Promise((_, reject) => (fail = reject)),
      refreshVcsStatus: () => Promise.resolve(null as never),
    });
    open("t1");
    store.runGitAction("push");
    open("t2");
    expect(git()).toEqual([false, [], ""]);
    fail(new Error("refused"));
    await Bun.sleep(0);
    expect(git()).toEqual([false, [], ""]);
    open("t1");
    expect(git()).toEqual([false, ["refused"], "Git failed: Error: refused"]);
    // Said once: the log stays until it is dismissed, the status line moves on.
    store.setStatus("Copied.");
    open("t2");
    open("t1");
    expect(git()).toEqual([false, ["refused"], "Copied."]);
  });

  it("Given actions in both checkouts, when one ends, then the other still runs", async () => {
    const ends = new Map<string, () => void>();
    const { store, open, git } = two({
      runGitPull: (cwd) => new Promise<void>((end) => ends.set(cwd, end)),
    });
    open("t1");
    store.pullGit();
    open("t2");
    store.pullGit();
    ends.get("/w/t1")!();
    await Bun.sleep(0);
    expect(git()).toEqual([true, [], "Pulling…"]);
    open("t1");
    expect(git()).toEqual([false, [], "Pulled."]);
    open("t2");
    expect(git()).toEqual([true, [], "Pulling…"]);
  });

  it("Given two machines with a checkout at one path, when a push on one fails, then only that one says so and is read again", async () => {
    let fail: (error: Error) => void = () => {};
    const asked: unknown[] = [];
    const f = fakeClient();
    const store = createStore(
      Object.assign(f.client, {
        runGitStackedAction: (_input, _onProgress, projectId) => {
          asked.push(["push", projectId]);
          return new Promise((_, reject) => (fail = reject));
        },
        refreshVcsStatus: (cwd, projectId) => {
          asked.push(["refresh", cwd, projectId]);
          return Promise.resolve({ refName: "theirs" } as never);
        },
        subscribeVcsStatus: (cwd, _onStatus, projectId) => {
          asked.push(["watch", cwd, projectId]);
          return () => {};
        },
      } satisfies Partial<TuiClient>),
    );
    store.start();
    f.pushShell(oneProjectTwoThreads);
    const open = (id: string, projectId: string) => {
      store.select({ kind: "thread", id });
      f.pushThread({ id, projectId, worktreePath: "/w/shop" } as never, null);
    };
    const git = () => {
      const { gitBusy, gitLog, status, vcsStatus } = store.getState();
      return [gitBusy, gitLog.map((line) => line.text), status, vcsStatus];
    };
    open("t1", "env-desktop:p1");
    store.runGitAction("push");
    open("t2", "p1");
    expect(git()).toEqual([false, [], "", null]);
    fail(new Error("refused"));
    await Bun.sleep(0);
    expect(git()).toEqual([false, [], "", null]);
    expect(asked).toEqual([
      ["watch", "/w/shop", "env-desktop:p1"],
      ["push", "env-desktop:p1"],
      ["watch", "/w/shop", "p1"],
      ["refresh", "/w/shop", "env-desktop:p1"],
    ]);
    open("t1", "env-desktop:p1");
    expect(git()).toEqual([false, ["refused"], "Git failed: Error: refused", null]);
  });
});

describe("outcomeLines", () => {
  const result = (over: Record<string, unknown>) =>
    ({
      commit: { status: "created", subject: "fix: keep the tax" },
      pr: { status: "skipped_not_requested" },
      toast: { title: "Committed", cta: { kind: "none" } },
      ...over,
    }) as never;

  it("names a generated message, and not one the user wrote", () => {
    expect(outcomeLines(result({}), true)).toEqual(["Message: fix: keep the tax"]);
    expect(outcomeLines(result({}), false)).toEqual([]);
    expect(outcomeLines(null, true)).toEqual([]);
  });

  it("names the branch of a pull request whose link could not be looked up", () => {
    const pr = { status: "created", headBranch: "feature/tax", baseBranch: "main" };
    expect(outcomeLines(result({ pr }), false)).toEqual([
      "PR opened for feature/tax; its link could not be looked up.",
    ]);
  });
});

describe("project folders", () => {
  const twoProjects = shell(
    [
      { id: "p1", title: "One" },
      { id: "p2", title: "Two" },
    ],
    ["a1:p1", "a2:p1", "b1:p2"].map((spec) => {
      const [id, projectId] = spec.split(":") as [string, string];
      return { id, title: id, projectId, updatedAt: "2020-01-01T00:00:00.000Z" };
    }),
  );
  const start = (
    projectFolders = memoryProjectFolders({ on: true, order: "manual", closed: [] }),
  ) => {
    const f = fakeClient();
    const store = createStore(f.client, { projectFolders });
    store.start();
    f.pushShell(twoProjects);
    const open = (id: string) => store.select({ kind: "thread", id });
    open("a1");
    /** Where the list's keys are: a folder, or the open thread. */
    const at = () => {
      const { focusedFolder, selection } = store.getState();
      return focusedFolder === null ? selection?.id : `folder ${focusedFolder}`;
    };
    return { store, open, at, kept: projectFolders };
  };

  it("Given folders, when the list's keys move, then they rest on folders and leave the open thread open", () => {
    const { store, at } = start();
    store.moveListFocus(-1);
    expect(at()).toBe("folder p1");
    expect(store.getState().selection?.id).toBe("a1");
    store.moveListFocus(-1);
    expect(at()).toBe("folder p1");
    const visited = [1, 2, 3, 4, 5].map(() => {
      store.moveListFocus(1);
      return at();
    });
    expect(visited).toEqual(["a1", "a2", "folder p2", "b1", "b1"]);
    store.moveListFocus(-1);
    store.leaveList();
    expect(at()).toBe("b1");
  });

  it("Given folders, when they are gone in and out of, then they close, open and give their first thread", () => {
    const { store, open, at } = start();
    const closed = () => [...store.getState().closedFolders];
    open("a2");
    expect(store.foldList("in")).toBe(false);
    expect(store.foldList("out")).toBe(true);
    expect([at(), closed()]).toEqual(["folder p1", []]);
    expect(store.foldList("out")).toBe(true);
    expect([at(), closed()]).toEqual(["folder p1", ["p1"]]);
    expect(store.foldList("out")).toBe(false);
    expect(store.foldList("in")).toBe(true);
    expect([at(), closed()]).toEqual(["folder p1", []]);
    expect(store.foldList("in")).toBe(true);
    expect(at()).toBe("a1");
  });

  it("Given a closed folder, when the next thread is asked for, then its hidden ones are passed over", () => {
    const { store, open, at } = start();
    store.toggleFolder("p2");
    open("a2");
    store.moveThreadSelection(1);
    expect(at()).toBe("a2");
    // Opened from elsewhere, a hidden thread is listed while it is open.
    open("b1");
    expect(at()).toBe("b1");
    store.moveThreadSelection(-1);
    expect(at()).toBe("a2");
  });

  it("Given a search, when a folder is toggled, then what was closed stays as it was", () => {
    const { store } = start();
    store.toggleFolder("p2");
    store.setFilter("one");
    store.toggleFolder("p1");
    expect([...store.getState().closedFolders]).toEqual(["p2"]);
  });

  it("Given the setting, when it and a folder change, then both are kept on this device", () => {
    const { store, kept } = start();
    store.toggleFolder("p1");
    expect(kept.load()).toEqual({ on: true, order: "manual", closed: ["p1"] });
    store.setProjectOrder("created_at");
    store.setProjectFolders(false);
    expect(kept.load()).toEqual({ on: false, order: "created_at", closed: ["p1"] });
    expect(store.foldList("out")).toBe(false);
    store.setProjectFolders(true);
    const next = start(kept).store.getState();
    expect([...next.closedFolders]).toEqual(["p1"]);
    expect(next.projectOrder).toBe("created_at");
  });
});

describe("threads found by what was said in them", () => {
  const at = "2020-01-01T00:00:00.000Z";
  type Found = Awaited<ReturnType<TuiClient["searchMessages"]>>;
  const threads = ["Fix cart", "Rollout", "Old"].map((title, index) => ({
    id: `t${index + 1}`,
    title,
    projectId: "p1",
    updatedAt: at,
    ...(title === "Old" ? { archivedAt: at } : {}),
  }));
  /** A store whose MC answers each search when the test says so. */
  const searching = (snapshot = shell([{ id: "p1", title: "Shop" }], threads)) => {
    const f = fakeClient();
    const asked: Array<{ query: string; answer: PromiseWithResolvers<Found> }> = [];
    const read: unknown[] = [];
    const searchMessages = (query: string) => {
      const answer = Promise.withResolvers<Found>();
      asked.push({ query, answer });
      return answer.promise;
    };
    const readSettledThreads = async (ask: unknown) => (read.push(ask), []);
    const store = createStore({ ...f.client, searchMessages, readSettledThreads } as TuiClient);
    store.start();
    f.pushShell(snapshot);
    /** The MC finds the words in these threads. */
    const finds = async (index: number, ids: string[], unasked: string[] = []) => {
      const matches = ids.map((threadId) => ({ threadId, snippet: `says so in ${threadId}` }));
      asked[index]!.answer.resolve({ matches, unasked });
      await Bun.sleep(0);
    };
    const said = () => [...saidFor(store.getState())];
    return { store, asked, read, finds, said, queries: () => asked.map(({ query }) => query) };
  };

  it("are asked for one search at a time, and only the last words typed are shown", async () => {
    const { store, finds, said, queries } = searching();
    for (const filter of ["r", "ra", "rat", "rate"]) store.setFilter(filter);
    // One letter is too little to search messages for.
    expect(queries()).toEqual(["ra"]);
    await finds(0, ["t1"]);
    expect(said()).toEqual([]);
    expect(queries()).toEqual(["ra", "rate"]);
    await finds(1, ["t2"]);
    expect(said()).toEqual([["t2", "says so in t2"]]);
    // Nothing names a thread so, and the one found is the one Enter opens.
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t2" });
    store.setFilter("rates");
    expect(said()).toEqual([]);
  });

  it("keep which message it was, where the MC says", async () => {
    const { store, asked } = searching();
    store.setFilter("rate");
    const found = { snippet: "the rate", messageCreatedAt: at };
    const matches = [
      { ...found, threadId: "t1", source: "user" },
      { ...found, threadId: "t2", source: "assistant", messageCreatedAt: null },
      { threadId: "t3", snippet: "the rate" },
    ];
    asked[0]!.answer.resolve({ matches, unasked: [] });
    await Bun.sleep(0);
    expect([...store.getState().messageMatches.places]).toEqual([
      ["t1", { role: "user", createdAt: at, query: "rate" }],
    ]);
  });

  it("are forgotten when the search is left before its answer", async () => {
    const { store, finds, said, queries } = searching();
    store.setFilter("rate");
    store.setFilter("");
    const { selection } = store.getState();
    await finds(0, ["t2"]);
    expect(said()).toEqual([]);
    expect(store.getState().selection).toEqual(selection);
    expect(queries()).toEqual(["rate"]);
  });

  it("leave the selection on a thread the filter names", async () => {
    const { store, finds } = searching();
    store.setFilter("cart");
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t1" });
    await finds(0, ["t2", "t1"]);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "t1" });
  });

  it("are read when the list left them out", async () => {
    const snapshot = Object.assign(shell([{ id: "p1", title: "Shop" }], threads), {
      settledLeftOut: [{ projectId: "p1", plugin: false, count: 9 }],
    });
    const { store, finds, read } = searching(snapshot);
    store.setFilter("rate");
    await finds(0, ["t2", "t9"]);
    expect(read).toContainEqual({ threadIds: ["t9"] });
  });

  it("say what could not be searched, and are searched again for the next words", async () => {
    const { store, asked, finds, queries } = searching();
    store.setFilter("rate");
    await finds(0, [], ["work"]);
    expect(store.getState()).toMatchObject({
      status: "The messages on work could not be searched.",
      statusKind: "warning",
    });
    store.setFilter("rates");
    asked[1]!.answer.reject(new Error("no answer"));
    await Bun.sleep(0);
    expect(store.getState().status).toBe("Messages could not be searched: no answer");
    store.setFilter("rates ");
    expect(queries()).toEqual(["rate", "rates", "rates"]);
    // Nobody waits for the answer any more.
    store.setFilter("");
    store.setStatus("Copied.");
    asked[2]!.answer.reject(new Error("no answer"));
    await Bun.sleep(0);
    expect(store.getState().status).toBe("Copied.");
  });
});

describe("settled threads the shell left out", () => {
  const at = "2020-01-01T00:00:00.000Z";
  const leftOut = (...left: ReadonlyArray<[projectId: string, plugin: boolean]>) =>
    ({
      ...shell(
        [{ id: "p1", title: "Shop" }],
        [{ id: "t1", title: "Now", projectId: "p1", updatedAt: at }],
      ),
      settledLeftOut: left.map(([projectId, plugin]) => ({ projectId, plugin, count: 40 })),
    }) as unknown as OrchestrationShellSnapshot;
  /** A store on a list that left some out; the test answers each read. */
  const reading = (snapshot = leftOut(["p1", false], ["p1", true])) => {
    const f = fakeClient();
    const asked: Array<{ ask: unknown; answer: PromiseWithResolvers<ReadonlyArray<string>> }> = [];
    const readSettledThreads = (ask: unknown) => {
      const answer = Promise.withResolvers<ReadonlyArray<string>>();
      asked.push({ ask, answer });
      return answer.promise;
    };
    const store = createStore({ ...f.client, readSettledThreads } as TuiClient);
    store.start();
    f.pushShell(snapshot);
    return { ...f, store, asked, asks: () => asked.map(({ ask }) => ask) };
  };

  it("are counted in the status", () => {
    expect(reading().store.getState().status).toBe("1 project(s) · 81 thread(s)");
  });

  it("are read a page at a time, a plugin's only while those are shown", () => {
    const { store, asks } = reading();
    store.loadMore(SIDEBAR_SETTLED_SECTION_ID);
    expect(asks()).toEqual([{ projectIds: ["p1"], plugin: false, limit: 25 }]);
    store.setShowSettledPluginThreads(true);
    store.loadMore(SIDEBAR_SETTLED_SECTION_ID);
    expect(asks().slice(1)).toEqual([
      { projectIds: ["p1"], plugin: false, limit: 25 },
      { projectIds: ["p1"], plugin: true, limit: 25 },
    ]);
  });

  it("are searched one search at a time, for the last words typed", async () => {
    const { store, asked, asks } = reading();
    for (const filter of ["b", "bi", "bill"]) store.setFilter(filter);
    expect(asks()).toEqual([{ query: "b" }]);
    asked[0]!.answer.resolve([]);
    await asked[0]!.answer.promise;
    await Promise.resolve();
    await Promise.resolve();
    expect(asks()).toEqual([{ query: "b" }, { query: "bill" }]);
  });

  it("are read by id when one is opened, which stays open meanwhile", () => {
    const { store, asks, pushShell } = reading();
    store.select({ kind: "thread", id: "old" });
    pushShell(leftOut(["p1", false]));
    expect(asks()).toEqual([{ threadIds: ["old"] }]);
    expect(store.getState().selection).toEqual({ kind: "thread", id: "old" });
    store.select({ kind: "thread", id: "t1" });
    expect(asks()).toHaveLength(1);
  });

  it("say why when they cannot be read", async () => {
    const { store, asked } = reading();
    store.loadMore(SIDEBAR_SETTLED_SECTION_ID);
    asked[0]!.answer.reject(new Error("no answer"));
    await asked[0]!.answer.promise.catch(() => {});
    await Promise.resolve();
    expect(store.getState()).toMatchObject({
      status: "Older settled threads could not be read: no answer",
      statusKind: "error",
    });
  });

  it("are not asked for when the list has every thread", () => {
    const { store, asks } = reading(leftOut());
    store.loadMore(SIDEBAR_SETTLED_SECTION_ID);
    store.setFilter("bill");
    store.select({ kind: "thread", id: "gone" });
    expect(asks()).toEqual([]);
  });
});

describe("a side chat", () => {
  const plan = { id: "plan", projectId: "p1", updatedAt: "2020-01-01T00:00:00.000Z" };
  const lineage = { parentThreadId: "plan", relationshipToParent: "fork", sideChat: true };
  const aside = { ...plan, id: "aside", title: "Why clamp?", lineage };
  const other = { ...plan, id: "other", updatedAt: "2020-01-02T00:00:00.000Z" };
  const open = () => {
    const f = fakeClient();
    const store = createStore(f.client);
    store.start();
    f.pushShell(shell([{ id: "p1", title: "P1" }], [other, plan, aside]));
    store.select({ kind: "thread", id: "aside" });
    return { ...f, store, selected: () => store.getState().selection?.id };
  };

  it("stays open through the list's updates, and leaves the user in its thread once it is gone", () => {
    const { pushShell, selected } = open();
    pushShell(shell([{ id: "p1", title: "P1" }], [other, plan, aside]));
    expect(selected()).toBe("aside");
    pushShell(shell([{ id: "p1", title: "P1" }], [other, plan]));
    expect(selected()).toBe("plan");
  });

  it("steps to the threads around its own in the list", () => {
    const { store, selected } = open();
    store.moveThreadSelection(-1);
    expect(selected()).toBe("other");
  });

  it("has on its row what its thread says of it, for as long as the list says nothing", () => {
    const { store, pushShell, pushThread } = open();
    const read = { id: "aside", title: "Clamp", runtimeMode: "approval-required" };
    pushThread(read as unknown as OrchestrationThread, null);
    const row = () => store.getState().shell!.threads.find(({ id }) => id === "aside");
    expect(row()).toMatchObject({ title: "Clamp", runtimeMode: "approval-required" });
    pushShell(shell([{ id: "p1", title: "P1" }], [other, plan, aside]));
    expect(row()).toMatchObject({ title: "Clamp", runtimeMode: "approval-required" });
    // The next word of a reply changes nothing the row shows, so the list is not drawn again.
    const { shell: before } = store.getState();
    pushThread({ ...read, messages: [{}] } as unknown as OrchestrationThread, null);
    expect(store.getState().shell).toBe(before);
  });
});

describe("threads the user hides", () => {
  const all = [
    { id: "t1", projectId: "p1", updatedAt: "2026-07-01T00:00:00.000Z" },
    { id: "t2", projectId: "p1", updatedAt: "2026-07-01T00:00:00.000Z" },
    {
      id: "aside",
      projectId: "p1",
      updatedAt: "2026-07-01T00:00:00.000Z",
      lineage: { parentThreadId: "t2", relationshipToParent: "fork", sideChat: true },
    },
  ];
  const listing = (...ids: string[]) =>
    shell(
      [{ id: "p1", title: "Shop" }],
      all.filter(({ id }) => ids.includes(id)),
    );
  const whole = listing("t1", "t2", "aside");
  const hiding = (...ids: string[]) => ({ ...listing(...ids), whole });
  const open = (store: ReturnType<typeof createStore>) => store.getState().selection?.id;
  function started() {
    const { client, pushShell, threadSubs } = fakeClient();
    const store = createStore(client);
    store.start();
    return { store, pushShell, threadSubs };
  }

  it("are left when they are on screen, a side chat with its thread", () => {
    const { store, pushShell, threadSubs } = started();
    pushShell(whole);
    for (const id of ["t2", "aside"]) {
      store.select({ kind: "thread", id });
      expect(open(store)).toBe(id);
      threadSubs.length = 0;
      pushShell(hiding("t1"));
      expect(open(store)).toBe("t1");
      expect(threadSubs).toEqual(["t1"]);
      pushShell(whole);
    }
  });

  it("are left when nobody listed them, once hiding is switched on", () => {
    const { store, pushShell } = started();
    pushShell(whole);
    store.openMade("linked");
    pushShell(whole);
    expect(open(store)).toBe("linked");
    pushShell(hiding("t1"));
    expect(open(store)).toBe("t1");
  });

  it("do not stay open when they are made hidden, and a shown one does", () => {
    const { store, pushShell } = started();
    pushShell(hiding("t1"));
    store.openMade("made");
    pushShell(hiding("t1"));
    expect(open(store)).toBe("made");
    store.openMade("t2");
    pushShell(hiding("t1"));
    expect(open(store)).toBe("t1");
  });

  it("are not opened, nor is one nobody can judge", () => {
    const { store, pushShell } = started();
    pushShell(hiding("t1"));
    for (const id of ["t2", "unseen"]) {
      store.select({ kind: "thread", id });
      expect(open(store)).toBe("t1");
      expect(store.getState().status).toBe(
        "That thread is not shown while tagged threads are hidden.",
      );
    }
  });
});
