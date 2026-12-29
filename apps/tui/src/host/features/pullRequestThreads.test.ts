import { expect, it } from "bun:test";
import type { PullRequestListEntry } from "@hal-c2/contracts";

import type { PickRequest } from "../composerState.ts";
import type { FeatureKit } from "./kit.ts";
import { pullRequestThreads } from "./pullRequestThreads.ts";

const ENTRY = {
  projectId: "p1",
  host: "github.com",
  repository: "acme/shop",
  number: 42,
  title: "Add tax",
  url: "https://github.com/acme/shop/pull/42",
} as PullRequestListEntry;
const link = (over: object = {}) => ({ ...ENTRY, source: "manual", notify: null, ...over });

function setup(row: Record<string, unknown> = {}, threads: object[] = [], refusal?: string) {
  const open: Record<string, unknown> = { id: "t1", pullRequests: [], ...row };
  const state = {
    selection: { kind: "thread", id: "t1" },
    detail: null,
    shell: { threads: [open] },
  };
  const calls: unknown[][] = [];
  const statuses: string[] = [];
  const menus: PickRequest[] = [];
  const started: unknown[] = [];
  const call =
    (name: string) =>
    async (...args: unknown[]) => {
      calls.push([name, ...args]);
      if (refusal) throw new Error(refusal);
    };
  const kit = {
    client: {
      watchPullRequest: call("watch"),
      linkPullRequest: call("link"),
      linkedThreads: async () => ({ threads }),
    },
    store: { getState: () => state },
    state: { get: () => null },
    status: (text: string) => statuses.push(text),
    track: (promise: Promise<unknown>) => promise,
    menu: (request: PickRequest) => void menus.push(request),
    dispatch: (action: string, payload: unknown) => calls.push([action, payload]),
  } as unknown as FeatureKit;
  const feature = pullRequestThreads(
    kit,
    (...args) => started.push(args),
    (error) => (error as Error).message,
  );
  const settle = () => new Promise<void>((resolve) => setImmediate(resolve));
  return { ...feature, open, state, calls, statuses, menus, started, settle };
}
const TARGET = { host: "github.com", repository: "acme/shop", number: 42, url: ENTRY.url };

it("links a pull request the thread has not to watch it, and ends the watch on one it has", async () => {
  const fresh = setup();
  expect(fresh.watchOption(ENTRY)!.label).toBe("Watch for changes");
  fresh.watchOption(ENTRY)!.run();
  await fresh.settle();
  expect(fresh.calls).toEqual([["link", "t1", TARGET]]);
  expect(fresh.statuses.at(-1)).toBe("Watching #42.");

  const watching = setup({ pullRequests: [link()] });
  expect(watching.watchOption(ENTRY)!.label).toBe("Stop watching");
  watching.watchOption(ENTRY)!.run();
  await watching.settle();
  expect(watching.calls).toEqual([["watch", "t1", TARGET, false]]);

  // Linked with every kind of news off: watched again, not linked twice.
  const quiet = setup({ pullRequests: [link({ notify: [] })] });
  quiet.watchOption(ENTRY)!.run();
  expect(quiet.calls).toEqual([["watch", "t1", TARGET, true]]);
});

it("does not take the same number of another host or repository for the one watched", () => {
  for (const other of [{ host: "git.example.org" }, { repository: "acme/docs" }])
    expect(setup({ pullRequests: [link(other)] }).watchOption(ENTRY)!.label).toBe(
      "Watch for changes",
    );
});

it("watches for the thread it was offered in, as it is linked by then", () => {
  const { watchOption, open, state, calls } = setup();
  const offered = watchOption(ENTRY)!;
  // While the menu was open the agent linked it, and another thread came on screen.
  open.pullRequests = [link({ notify: [] })];
  state.selection = { kind: "thread", id: "t2" };
  offered.run();
  expect(calls).toEqual([["watch", "t1", TARGET, true]]);
});

it("offers no watch where the MC refuses one, and says a refusal without control characters", async () => {
  for (const row of [
    { archivedAt: "2026-12-28T10:00:00.000Z" },
    { settledOverride: "settled" },
    { lineage: { relationshipToParent: "subagent" } },
  ])
    expect(setup(row).watchOption(ENTRY)).toBeNull();
  const refused = setup({}, [], "Not \u001b[31mallowed.");
  refused.watchOption(ENTRY)!.run();
  await refused.settle();
  expect(refused.statuses.at(-1)).toBe("Not allowed.");
});

it("keeps settled threads apart, leaves archived ones out and cleans every title", async () => {
  const thread = (id: string, over: object = {}) => ({
    id,
    title: `Thread ${id}`,
    archivedAt: null,
    settled: false,
    ...over,
  });
  const { continueIn, menus, calls, started, settle } = setup({}, [
    thread("a", { title: "Fix\u001b[31m tax" }),
    thread("b", { settled: true }),
    thread("c", { archivedAt: "2026-12-28T10:00:00.000Z" }),
  ]);
  const workspace = { projectId: "p1", cwd: "/repo" } as never;
  continueIn(ENTRY, workspace);
  await settle();
  expect(menus[0]!.options.map(({ label }) => label)).toEqual([
    "Fix tax",
    "Settled threads…",
    "Start a new thread",
  ]);
  menus[0]!.onChoose("settled");
  expect(menus[1]!.options.map(({ label }) => label)).toEqual(["Thread b", "Start a new thread"]);
  menus[1]!.onChoose("open:b");
  expect(calls).toEqual([["thread.open", expect.objectContaining({ unlisted: true })]]);
  menus[1]!.onChoose("new");
  expect(started).toEqual([[workspace, "p1", ENTRY.url]]);
});
