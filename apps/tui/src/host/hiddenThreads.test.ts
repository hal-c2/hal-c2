import { expect, it } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import { addThread, flush, ui } from "../../features/support/environment.ts";
import { chooseCommand, fromMenu, listedTitles } from "../../features/support/threadUi.ts";
import { pressKey, type World } from "../../features/support/world.ts";
import type { TuiClient } from "../connection.ts";
import { type TuiShellSnapshot, withSideChats } from "../orchestrationV2Adapter.ts";
import type { TuiSelectState } from "./composerState.ts";
import { hidingTaggedThreads, mayShow, sayable, UNSAID, wholeShell } from "./hiddenThreads.ts";

/** An MC whose list and settings come when the test says. */
function mc() {
  let tell: (shell: TuiShellSnapshot) => void = () => {};
  let say: (settings: unknown) => void = () => {};
  const stopped: string[] = [];
  const linked = ["open", "secret", "unseen"].map((id) => ({ id }));
  const client = hidingTaggedThreads({
    subscribeShell: (listener: typeof tell) => {
      tell = listener;
      return () => stopped.push("shell");
    },
    subscribeServerSettings: (listener: typeof say) => {
      say = listener;
      return () => stopped.push("settings");
    },
    linkedThreads: async () => ({ threads: linked }),
  } as unknown as TuiClient);
  const seen: TuiShellSnapshot[] = [];
  const stop = client.subscribeShell((shell) => seen.push(shell));
  return {
    client,
    seen,
    stop,
    stopped,
    list: (fields: object = {}) => {
      const shell = {
        projects: [],
        threads: [
          { id: "open", projectId: "p" },
          { id: "secret", projectId: "p", tags: ["demo"] },
          { id: "theirs", projectId: "env-laptop:p", tags: ["demo"] },
        ],
        settledLeftOut: [{ projectId: "p", plugin: false, count: 17 }],
        ...fields,
      } as unknown as TuiShellSnapshot;
      tell(shell);
      return shell;
    },
    set: (on: boolean, more: object = {}) =>
      say({
        ...DEFAULT_SERVER_SETTINGS,
        hiddenThreadTags: ["demo"],
        hideTaggedThreads: on,
        ...more,
      }),
  };
}
const laptop = (hiddenTags?: ReadonlyArray<string> | null) => ({
  machines: [
    { id: "env-here", label: "here", online: true },
    {
      id: "env-laptop",
      label: "laptop",
      online: true,
      ...(hiddenTags === undefined ? {} : { hiddenTags }),
    },
  ],
});
const ids = (shell: TuiShellSnapshot | null | undefined) =>
  shell?.threads.map(({ id }) => id as string);

it("passes the list through as it is while no machine hides tags", () => {
  const { seen, list, set } = mc();
  set(false);
  const shell = list(laptop(null));
  expect(seen).toEqual([shell]);
  expect(seen[0]).toBe(shell);
  expect(wholeShell(seen[0]!)).toBe(shell);
});

it("leaves hidden threads out of the list, with every count that would tell of them", () => {
  const { seen, list, set } = mc();
  set(true);
  const shell = list(laptop(null));
  const now = seen.at(-1)!;
  expect(ids(now)).toEqual(["open", "theirs"]);
  expect(now.settledLeftOut).toBeUndefined();
  // What is not display still has all of it.
  expect(wholeShell(now)).toBe(shell);
  expect([mayShow(now, "open"), mayShow(now, "secret"), mayShow(now, "unseen")]).toEqual([
    true,
    false,
    false,
  ]);
});

it("judges each thread by its own machine, and again when that machine says otherwise", () => {
  const { seen, list, set } = mc();
  set(false);
  list(laptop(["demo"]));
  expect(ids(seen.at(-1))).toEqual(["open", "secret"]);
  list(laptop(null));
  expect(ids(seen.at(-1))).toEqual(["open", "secret", "theirs"]);
});

it("holds tagged threads back until their machine has said what it hides", () => {
  const { seen, list, set } = mc();
  list(laptop());
  expect(ids(seen.at(-1))).toEqual(["open"]);
  set(false);
  expect(ids(seen.at(-1))).toEqual(["open", "secret"]);
});

it("decides again only for a change of the list or of what is hidden", () => {
  const { seen, list, set } = mc();
  set(true);
  list();
  expect(seen).toHaveLength(1);
  set(true, { snoozeLimitedThreads: true });
  expect(seen).toHaveLength(1);
  set(false);
  expect(seen).toHaveLength(2);
  expect(ids(seen.at(-1))).toEqual(["open", "secret", "theirs"].slice(0, 2));
});

it("hides a side chat by its own tag, and not what its thread's row says of it", () => {
  const { seen, list, set } = mc();
  const asks = [{ id: "r", kind: "command_approval", createdAt: DateTime.makeUnsafe(0) }];
  const chat = (threadId: string, tags?: string[]) => ({
    threadId,
    title: threadId,
    createdAt: DateTime.makeUnsafe(0),
    ...(tags ? { tags } : {}),
  });
  const rows = (tags?: string[]) =>
    withSideChats(
      { id: "open", projectId: "p" } as never,
      [
        { ...chat("aside", tags), pendingRuntimeRequests: asks },
        { ...chat("other"), pendingRuntimeRequests: [] },
      ] as never,
    );
  set(true);
  list({ threads: rows(["demo"]) });
  expect(ids(seen.at(-1))).toEqual(["open", "other"]);
  expect(seen.at(-1)!.threads[0]!.sideChatRequest).toBeUndefined();
  list({ threads: rows() });
  expect(ids(seen.at(-1))).toEqual(["open", "aside", "other"]);
  expect(seen.at(-1)!.threads[0]!.sideChatRequest?.threadId).toBe("aside");
});

it("says on a row what is asked under it by threads that are shown, whoever outranks them", () => {
  const { seen, list, set } = mc();
  const quiet = {
    projectId: "p",
    archivedAt: null,
    hasPendingApprovals: false,
    hasPendingUserInput: false,
  };
  const asking = (id: string, kind: string, sideChat: boolean, tags: string[] = []) => ({
    ...quiet,
    id,
    tags,
    lineage: {
      rootThreadId: "open",
      parentThreadId: "open",
      relationshipToParent: sideChat ? "fork" : "subagent",
      sideChat,
    },
    session: { status: "running" },
    hasPendingApprovals: kind === "approval",
    hasPendingUserInput: kind === "input",
    openRequests: [{ id: `r-${id}`, kind }],
  });
  const open = () => seen.at(-1)!.threads.find(({ id }) => id === "open")!;
  const secret = [
    asking("w1", "approval", false, ["demo"]),
    asking("c1", "approval", true, ["demo"]),
  ];
  const rows = (...more: object[]) => list({ threads: [{ ...quiet, id: "open" }, ...more] });
  set(false);
  rows(...secret, asking("w2", "input", false), asking("c2", "input", true));
  expect(open()).toMatchObject({
    hasPendingApprovals: true,
    childRequest: { threadId: "w1" },
    sideChatRequest: { threadId: "c1" },
    openRequests: [{ id: "r-w1" }],
  });
  set(true);
  expect(open()).toMatchObject({
    hasPendingApprovals: false,
    childRequest: { threadId: "w2", kind: "input" },
    sideChatRequest: { threadId: "c2", kind: "input" },
  });
  expect(open().openRequests).toBeUndefined();
  rows(...secret);
  expect(open()).toEqual({ ...quiet, id: "open" } as never);
});

it("replaces a text that names a hidden thread, and no other", () => {
  const long = "A title so long that most places cut it short";
  const threads = ["Fix login", "log", "Shown", long].map((title, n) => ({ id: `t${n}`, title }));
  const whole = { threads } as unknown as TuiShellSnapshot;
  const shell = { threads: [threads[2]], whole } as unknown as TuiShellSnapshot;
  expect(sayable(whole, "Fix login is busy.")).toBe("Fix login is busy.");
  for (const text of ["Fix login is busy.", "“log” moved", `Moving ${long.slice(0, 30)}…`])
    expect(sayable(shell, text)).toBe(UNSAID);
  for (const text of ["", "Shown is busy.", "Nothing to login to.", "A title so long"])
    expect(sayable(shell, text)).toBe(text);
});

/** An MC whose list, settings and open thread come when the test says; `given` is each title told. */
function readingOne() {
  const given: string[] = [];
  let send: (thread: unknown) => void = () => {};
  let tell: (shell: unknown) => void = () => {};
  let say: (settings: unknown) => void = () => {};
  const client = hidingTaggedThreads({
    subscribeShell: (listener: typeof tell) => ((tell = listener), () => {}),
    subscribeServerSettings: (listener: typeof say) => ((say = listener), () => {}),
    subscribeThread: (_id: string, listener: typeof send) => ((send = listener), () => {}),
  } as unknown as TuiClient);
  client.subscribeShell(() => {});
  client.subscribeThread("open" as never, (thread) => {
    const { subagents } = thread as unknown as { subagents: { title: string | null }[] };
    given.push(String(subagents[0]!.title));
  });
  return {
    given,
    list: (...rows: object[]) =>
      tell({ threads: [{ id: "open", projectId: "p" }, ...rows], projects: [] }),
    works: (title: string) =>
      send({ activities: [], subagents: [{ id: "t", childThreadId: "w", title, prompt: "" }] }),
    hide: (on: boolean) =>
      say({ ...DEFAULT_SERVER_SETTINGS, hiddenThreadTags: ["demo"], hideTaggedThreads: on }),
  };
}

it("holds back a thread's subagents until the first list, once the settings hide tags", () => {
  const tagged = { id: "w", projectId: "p", tags: ["demo"] };
  // The settings first: nothing can be judged, and then it can.
  for (const [row, told] of [
    [tagged, ["null"]],
    [{ id: "w", projectId: "p" }, ["null", "Count"]],
  ] as const) {
    const { given, list, works, hide } = readingOne();
    hide(true);
    works("Count");
    expect(given).toEqual(["null"]);
    list(row);
    expect(given).toEqual([...told]);
  }
  // The thread first, then the settings, then the list.
  const late = readingOne();
  late.works("Count");
  late.hide(true);
  expect(late.given).toEqual(["Count", "null"]);
  late.list(tagged);
  expect(late.given.at(-1)).toBe("null");
  // Hiding is off again before any list came.
  const off = readingOne();
  off.hide(true);
  off.works("Count");
  off.hide(false);
  expect(off.given).toEqual(["null", "Count"]);
  off.list(tagged);
  expect(off.given).toHaveLength(2);
});

it("gives a thread again with the first list, where that is the first to say tags are hidden", () => {
  const { given, list, works } = readingOne();
  works("Count");
  expect(given).toEqual(["Count"]);
  // No settings yet: a tagged thread is held back until its machine has said what it hides.
  list({ id: "w", projectId: "p", tags: ["demo"] });
  expect(given).toEqual(["Count", "null"]);
});

it("says what a new subagent does once the list has it, whichever of the two comes first", () => {
  const { given, list, works, hide } = readingOne();
  const worker = { id: "w", projectId: "p" };
  hide(true);
  list();
  works("Count");
  expect(given).toEqual(["null"]);
  // Another thread is no news to it.
  list({ id: "other", projectId: "p" });
  expect(given).toEqual(["null"]);
  list(worker);
  expect(given).toEqual(["null", "Count"]);
  // And told once: it waits for nobody now.
  list(worker, { id: "more", projectId: "p" });
  expect(given).toHaveLength(2);
  list({ ...worker, tags: ["demo"] });
  expect(given.at(-1)).toBe("null");
  works("Count on");
  list({ ...worker, tags: ["demo"] }, { id: "last", projectId: "p" });
  expect(given.slice(2)).toEqual(["null", "null"]);
});

it("leaves out a pull request's threads that are hidden or not loaded", async () => {
  const { client, list, set } = mc();
  const linked = async () =>
    (await client.linkedThreads({} as never)).threads.map(({ id }) => id as string);
  set(true);
  list(laptop(null));
  expect(await linked()).toEqual(["open"]);
  set(false);
  expect(await linked()).toEqual(["open", "secret", "unseen"]);
});

it("stops following the MC with its last listener", () => {
  const { client, stop, stopped } = mc();
  const other = client.subscribeShell(() => {});
  stop();
  expect(stopped).toEqual([]);
  other();
  expect(stopped.toSorted()).toEqual(["settings", "shell"]);
});

it("deletes and removes by every thread, hidden ones too", async () => {
  const ctx = { tags: [], cleanups: [] } as unknown as World;
  const asked = () => ctx.host!.state.get("select") as TuiSelectState;
  try {
    const worktreePath = "/work/trees/spike";
    addThread(ctx, "Shown", { worktreePath });
    addThread(ctx, "Secret", { worktreePath, tags: ["demo"] });
    addThread(ctx, "Notes");
    await ui(ctx);
    ctx.fake!.settings.emitServerSettings({
      ...DEFAULT_SERVER_SETTINGS,
      hiddenThreadTags: ["demo"],
      hideTaggedThreads: true,
    });
    await flush(ctx);
    expect(listedTitles(ctx).toSorted()).toEqual(["Notes", "Shown"]);

    // The hidden thread works in the worktree: nothing offers to remove it.
    await fromMenu(ctx, "Shown", "Delete");
    await pressKey(ctx, "y");
    await flush(ctx);
    expect(ctx.fake!.calls.some(({ method }) => method === "deleteThread")).toBe(true);
    expect(asked().open).toBe(false);

    // And it goes with its project, which the question has to say.
    await chooseCommand(ctx, "Remove project shop…");
    expect(JSON.stringify(asked().options)).toContain("its 2 threads");
  } finally {
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
  }
});
