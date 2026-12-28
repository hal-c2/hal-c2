import { describe, expect, it } from "bun:test";

import type { FeatureKit } from "./kit.ts";
import { createRepositoryFeature } from "./repository.ts";

type Menu = {
  options: Array<{ label: string; value: string }>;
  onChoose: (value: string) => void;
  onSearch?: (query: string) => void;
};

const HEAD = "a".repeat(40);

/**
 * Opens the actions of pull request 42, which the MC reports with `permissions` and whatever
 * `detail` says instead. Every action is refused with `refusal` when there is one.
 */
async function openActions(
  permissions: Record<string, unknown>,
  detail: Record<string, unknown> = {},
  refusal?: string,
  client: Record<string, unknown> = {},
  onUpdate: (next: Pick<Menu, "options">) => void = () => {},
  over: Record<string, unknown> = {},
) {
  const menus: Menu[] = [];
  const statuses: string[] = [];
  const ran: unknown[] = [];
  const pending: Array<Promise<unknown>> = [];
  const entry = {
    projectId: "p1",
    host: "github.com",
    repository: "acme/shop",
    number: 42,
    title: "Add tax",
    headBranch: "tax",
    baseBranch: "main",
    isDraft: false,
  };
  const kit = {
    client: {
      listPullRequests: async () => ({ entries: [entry], errors: [], providers: [] }),
      pullRequestDetail: async () => ({
        title: "Add tax",
        state: "open",
        isDraft: false,
        headSha: HEAD,
        workflowApprovalsRequired: 2,
        capabilities: {
          actions: ["close", "approve-workflows", "merge", "enable-auto-merge"],
          labels: false,
          reviewers: { request: permissions.requestReviewers === true, listCandidates: true },
        },
        mergeCapabilities: {},
        viewerPermissions: permissions,
        ...detail,
      }),
      runPullRequestAction: async (input: unknown) => {
        ran.push(input);
        if (refusal) throw new Error(refusal);
      },
      reviewerCandidates: async () => ({
        candidates: [
          { id: "core", login: "core", name: null, kind: "user", isRequested: false },
          { id: "core", login: "core", name: null, kind: "team", isRequested: false },
        ],
        truncated: false,
      }),
      requestReviewers: async (input: unknown) => void ran.push(input),
      ...client,
    },
    store: { getState: () => ({ vcsStatus: null }) },
    workspace: () => ({ projectId: "p1", cwd: "/repo" }),
    menu: (spec: Menu) => {
      menus.push(spec);
      return onUpdate;
    },
    state: { set: () => {} },
    status: (text: string) => statuses.push(text),
    track: <T>(promise: Promise<T>) => (pending.push(promise), promise),
    ...over,
  } as unknown as FeatureKit;
  const settle = async () => {
    while (pending.length > 0) await pending.shift();
  };
  createRepositoryFeature(kit).dispatch("repo.pullRequestActions", null);
  await settle();
  menus.at(-1)!.onChoose("42");
  await settle();
  return { menus, statuses, ran, settle };
}

describe("pull request actions", () => {
  it("approves workflows for the commit the user was shown, and names it for nothing else", async () => {
    const { menus, ran, settle } = await openActions({ actions: ["close", "approve-workflows"] });
    menus.at(-1)!.onChoose("approve-workflows");
    menus.at(-1)!.onChoose("close");
    await settle();
    expect(ran).toMatchObject([
      { number: 42, action: "approve-workflows", expectedHeadSha: HEAD },
      { number: 42, action: "close" },
    ]);
    expect(ran[1]).not.toHaveProperty("expectedHeadSha");
  });

  for (const action of ["merge", "enable-auto-merge"]) {
    it(`asks for ${action} of the commit the user was shown, with a method or without`, async () => {
      const plain = await openActions({ actions: [action] });
      plain.menus.at(-1)!.onChoose(action);
      await plain.settle();
      expect(plain.ran).toMatchObject([{ number: 42, action, expectedHeadSha: HEAD }]);

      const chosen = await openActions(
        { actions: [action] },
        { mergeCapabilities: { squash: true } },
      );
      chosen.menus.at(-1)!.onChoose(action);
      chosen.menus.at(-1)!.onChoose("squash");
      await chosen.settle();
      expect(chosen.ran).toMatchObject([
        { number: 42, action, mergeMethod: "squash", expectedHeadSha: HEAD },
      ]);
    });
  }

  it("names no commit when the host reported none", async () => {
    const { menus, ran, settle } = await openActions({ actions: ["merge"] }, { headSha: null });
    menus.at(-1)!.onChoose("merge");
    await settle();
    expect(ran).toHaveLength(1);
    expect(ran[0]).not.toHaveProperty("expectedHeadSha");
  });

  it("shows why a merge was refused once there are new commits", async () => {
    const refusal = "There are new commits since you read this, so it was not merged.";
    const { menus, statuses, settle } = await openActions({ actions: ["merge"] }, {}, refusal);
    menus.at(-1)!.onChoose("merge");
    await settle();
    expect(statuses.at(-1)).toContain(refusal);
  });

  it("names the pull request whose merge is refused once another thread is open, and ends its pending merge", async () => {
    let open = { id: "t1", number: 42 };
    let rows: ReadonlyArray<{ name: string; state: string }> = [];
    const refused = Promise.withResolvers<void>();
    const { menus, statuses, settle } = await openActions(
      { actions: ["merge"] },
      {},
      undefined,
      { runPullRequestAction: () => refused.promise },
      undefined,
      {
        workspace: () => ({ projectId: "p1", cwd: "/repo", threadId: open.id }),
        store: {
          getState: () => ({
            vcsStatus: null,
            selection: { kind: "thread", id: open.id },
            detail: {
              id: open.id,
              pullRequests: [
                {
                  host: "github.com",
                  repository: "acme/shop",
                  number: open.number,
                  url: `https://github.com/acme/shop/pull/${open.number}`,
                  snapshot: { state: "open", title: "Add tax", isDraft: false },
                },
              ],
            },
          }),
        },
        state: {
          set: (key: string, value: { rows: typeof rows }) => {
            if (key === "pullRequests") rows = value.rows;
          },
        },
      },
    );
    menus.at(-1)!.onChoose("merge");
    expect(rows.map((row) => row.state)).toEqual(["merging…"]);
    open = { id: "t2", number: 57 };
    refused.reject(new Error("The base branch was changed."));
    await settle();
    expect(statuses.at(-1)).toBe("#42: The base branch was changed.");
    expect(rows.map(({ name, state }) => [name, state])).toEqual([["◰ PR #57", "open"]]);
    // Nothing is left pending on its own thread either: once another merge ends, no older one shows.
    open = { id: "t1", number: 42 };
    menus.at(-1)!.onChoose("merge");
    await settle();
    expect(rows.map((row) => row.state)).toEqual(["open"]);
  });

  it("asks the team chosen, not the person of the same name", async () => {
    const { menus, ran, settle } = await openActions({
      actions: ["close"],
      requestReviewers: true,
    });
    const ask = menus.at(-1)!.options.find((option) => option.label.includes("reviewers"));
    menus.at(-1)!.onChoose(ask!.value);
    await settle();
    menus.at(-1)!.onChoose(menus.at(-1)!.options[1]!.value);
    await settle();
    expect(ran).toMatchObject([{ reviewers: [{ id: "core", kind: "team" }], requested: true }]);
  });

  it("looks past the first page for what is typed, one search at a time and the last one last", async () => {
    const person = (login: string, isRequested = false) => ({
      id: login,
      login,
      name: null,
      kind: "user",
      isRequested,
    });
    const queries: Array<string | undefined> = [];
    const answers: Array<() => void> = [];
    const updates: string[][] = [];
    const { menus, settle } = await openActions(
      { actions: ["close"], requestReviewers: true },
      {},
      undefined,
      {
        reviewerCandidates: ({ query }: { query?: string }) => {
          queries.push(query);
          if (query === undefined) {
            return Promise.resolve({ candidates: [person("ada")], truncated: true });
          }
          return new Promise((resolve) =>
            answers.push(() =>
              resolve({ candidates: [person("ada"), person(`${query}d`)], truncated: false }),
            ),
          );
        },
      },
      ({ options }) => updates.push(options.map((option) => option.label)),
    );
    menus
      .at(-1)!
      .onChoose(menus.at(-1)!.options.find((option) => option.label.includes("reviewers"))!.value);
    await settle();
    const search = menus.at(-1)!.onSearch!;
    search("z");
    search("ze");
    search("zee");
    expect(queries).toEqual([undefined, "z"]);
    answers.shift()!();
    await new Promise((resolve) => setImmediate(resolve));
    expect(queries).toEqual([undefined, "z", "zee"]);
    answers.shift()!();
    await settle();
    expect(queries).toHaveLength(3);
    // Nobody is listed twice, and the loaded ones stay first.
    expect(updates.at(-1)).toEqual(["[ ] ada", "[ ] zd", "[ ] zeed"]);
  });

  it("says why an action is missing when the host did not report the permission", async () => {
    const notice = "GitHub did not report which access you have on this repository.";
    const some = await openActions({ actions: ["close"], notice });
    expect(some.menus.at(-1)!.options.map((option) => option.value)).toEqual(["close"]);
    expect(some.statuses.at(-1)).toContain(notice);

    // With nothing left to offer, the empty answer says it too.
    const none = await openActions({ actions: [], notice });
    expect(none.menus).toHaveLength(1);
    expect(none.statuses.at(-1)).toContain(notice);
  });
});

it("says why publishing stops when the checkout's machine cannot say who is signed in", async () => {
  const statuses: unknown[] = [];
  const kit = {
    client: { discoverSourceControl: () => Promise.reject(new Error("studio is away")) },
    store: { getState: () => ({ vcsStatus: null }) },
    workspace: () => ({ projectId: "p1", cwd: "/repo" }),
    state: { set: () => {} },
    status: (text: string, kind: string) => statuses.push([text, kind]),
    track: <T>(promise: Promise<T>) => promise,
  } as unknown as FeatureKit;
  createRepositoryFeature(kit).dispatch("repo.publish", null);
  await Promise.resolve().then(() => {});
  expect(statuses).toEqual([["Could not read providers: studio is away", "error"]]);
});

describe("a pull request's review threads", () => {
  const thread = (id: string, over: Record<string, unknown> = {}) => ({
    id,
    path: "src/cart.ts",
    line: 12,
    isResolved: false,
    isOutdated: false,
    comments: [{ id: `c-${id}`, author: { login: "ada" }, body: "Keep the tax.\nPlease." }],
    ...over,
  });
  const review = { inlineComment: true, reply: true, resolve: true, verdicts: [] };
  const capabilities = {
    actions: [],
    reviewers: { request: false, listCandidates: false },
    review,
  };

  async function openThreads(permissions: Record<string, unknown>, held: () => unknown[]) {
    const sent: unknown[] = [];
    const opened = await openActions({ actions: [], ...permissions }, { capabilities }, undefined, {
      pullRequestActivity: async () => ({ overviewThreads: [], reviewThreads: held() }),
      setThreadResolution: async (input: unknown) => {
        sent.push(input);
        throw new Error("That thread is gone.");
      },
    });
    opened.menus.at(-1)!.onChoose("threads");
    await opened.settle();
    return { ...opened, sent };
  }

  it("names each thread's place, state and first line, control characters left out", async () => {
    const { menus } = await openThreads({ comment: true, resolve: true }, () => [
      thread("a", { isOutdated: true }),
      thread("b", { line: null, isResolved: true, path: "logo\u001b[31m.png" }),
    ]);
    expect(menus.at(-1)!.options).toMatchObject([
      { label: "src/cart.ts:12", description: "open · outdated · Keep the tax." },
      { description: "resolved · Keep the tax." },
    ]);
    expect(menus.at(-1)!.options[1]!.label).not.toContain("\u001b");
  });

  it("offers a reader who may not write nothing, and says so", async () => {
    const { menus, statuses } = await openThreads({}, () => [thread("a")]);
    const count = menus.length;
    menus.at(-1)!.onChoose("a");
    expect(menus).toHaveLength(count);
    expect(statuses.at(-1)).toBe("You may read the threads of #42, not change them.");
  });

  it("shows why the host refused, over the thread as it was", async () => {
    const { menus, statuses, sent, settle } = await openThreads({ resolve: true }, () => [
      thread("a"),
    ]);
    menus.at(-1)!.onChoose("a");
    expect(menus.at(-1)!.options.map(({ label }) => label)).toEqual(["Resolve"]);
    menus.at(-1)!.onChoose("resolve");
    await settle();
    expect(sent).toMatchObject([{ number: 42, threadId: "a", resolved: true }]);
    expect(statuses.at(-1)).toContain("That thread is gone.");
  });
});

it("counts a pull request's changes only where the host does", async () => {
  const capabilities = { actions: [], reviewers: {}, diff: true };
  const row = async (additions: number, deletions: number, changedFiles: number) => {
    const detail = { capabilities, additions, deletions, changedFiles };
    return (await openActions({ actions: [] }, detail)).menus.at(-1)!.options[0];
  };
  expect(await row(12, 4, 1)).toMatchObject({ description: "+12 -4 in 1 file." });
  // Azure DevOps counts nothing, and the MC sends zeros.
  expect(await row(0, 0, 0)).toMatchObject({ description: "Its files, line by line." });
});

describe("menus of a checkout's refs", () => {
  for (const [action, listed] of [
    ["repo.worktrees", "worktrees"],
    ["repo.switch", "branches"],
  ] as const) {
    it(`says it could not list ${listed} when ${action} fails`, async () => {
      const statuses: string[] = [];
      const pending: Array<Promise<unknown>> = [];
      const kit = {
        client: {
          listRefs: async () => {
            throw new Error("no git here");
          },
        },
        store: { getState: () => ({ vcsStatus: null }) },
        workspace: () => ({ projectId: "p1", cwd: "/repo" }),
        state: { set: () => {} },
        status: (text: string) => statuses.push(text),
        track: <T>(promise: Promise<T>) => (pending.push(promise), promise),
      } as unknown as FeatureKit;
      createRepositoryFeature(kit).dispatch(action, null);
      await Promise.all(pending);
      expect(statuses).toEqual([`Could not list ${listed}: no git here`]);
    });
  }
});

describe("a branch out in another checkout", () => {
  const PROJECT = "/repo/.claude/worktrees/x";
  const WORKTREE = "/worktrees/tax";
  const CHECKOUTS = { main: "/repo", x: PROJECT, tax: WORKTREE };

  /** Picks `branch` for a thread working in `cwd` of a project in a worktree inside its repository. */
  const pick = async (branch: string, cwd: string) => {
    const moves: unknown[] = [];
    const menus: Menu[] = [];
    const pending: Array<Promise<unknown>> = [];
    const kit = {
      client: {
        // As the MC lists them: current is the branch of the checkout it was asked from.
        listRefs: async (from: string) => ({
          refs: Object.entries(CHECKOUTS).map(([name, worktreePath]) => ({
            name,
            current: worktreePath === from,
            isDefault: name === "main",
            worktreePath,
          })),
        }),
        followRefs: () => () => {},
        moveThreadToCheckout: async (_threadId: string, to: unknown) => void moves.push(to),
      },
      store: {
        getState: () => ({
          vcsStatus: { isRepo: true },
          detail: null,
          selection: null,
          shell: { projects: [{ id: "p1", workspaceRoot: PROJECT }] },
        }),
        subscribe: () => () => {},
      },
      workspace: () => ({
        threadId: "t1",
        projectId: "p1",
        home: true,
        worktree: cwd !== PROJECT,
        cwd,
      }),
      menu: (spec: Menu) => void menus.push(spec),
      state: { set: () => {} },
      status: () => {},
      track: <T>(promise: Promise<T>) => (pending.push(promise), promise),
    } as unknown as FeatureKit;
    const settle = async () => {
      while (pending.length > 0) await pending.shift();
    };
    createRepositoryFeature(kit).dispatch("repo.switch", null);
    await settle();
    menus.at(-1)!.onChoose(branch);
    await settle();
    return moves;
  };

  it("takes the thread to that checkout, which may be the one around the project's own", async () => {
    expect(await pick("main", PROJECT)).toEqual([{ branch: "main", worktreePath: "/repo" }]);
    expect(await pick("main", WORKTREE)).toEqual([{ branch: "main", worktreePath: "/repo" }]);
  });

  it("takes the thread back to the project's folder for the branch that is out there", async () => {
    expect(await pick("x", WORKTREE)).toEqual([{ branch: "x", worktreePath: null }]);
  });
});
