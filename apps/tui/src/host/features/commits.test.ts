import { describe, expect, it } from "bun:test";

import type { DiffReview } from "../threadView.ts";
import { createCommitLinks, pickCommit } from "./commits.ts";
import type { FeatureKit } from "./kit.ts";

const url = (name: string) => `https://github.com/acme/shop/commit/${name.repeat(7)}`;
const landed = async () => {
  for (let i = 0; i < 3; i += 1) await new Promise((resolve) => setImmediate(resolve));
};

/** The links' side of a client: the test answers each request, and moves the user. */
function client() {
  const asked = new Map<string, { resolve: (value: never) => void; reject: (e: Error) => void }>();
  const ask = (key: string) => () =>
    new Promise<never>((resolve, reject) => asked.set(key, { resolve, reject }));
  const shown: string[] = [];
  const elsewhere: string[] = [];
  const timers: Array<() => void> = [];
  const menus: string[] = [];
  const state = { selection: { kind: "thread", id: "t1" }, status: "" };
  const kit = {
    client: {
      commitLink: (_cwd: string, link: string) => ask(`link ${link}`)(),
      commitDiff: (_cwd: string, sha: string) => ask(`diff ${sha}`)(),
      branchCommits: ask("commits"),
    },
    store: {
      getState: () => ({
        ...state,
        projectScopeIds: [],
        shell: { projects: [{ id: "p1" }], threads: [] },
      }),
    },
    state: { get: (key: string) => (key === "page" ? { kind: "thread" } : { open: false }) },
    facts: { machine: () => ({ id: "" }), can: () => true },
    workspace: () => ({ cwd: "/shop", projectId: "p1" }),
    mode: () => "compose",
    offline: () => false,
    nowMs: () => 0,
    track: <T>(promise: Promise<T>) => promise,
    after: (_ms: number, run: () => void) => {
      timers.push(run);
      return () => void timers.splice(timers.indexOf(run), 1);
    },
    status: (text: string) => void (state.status = text),
    menu: ({ title }: { title: string }) => void menus.push(title),
    showDiff: (review: DiffReview) => void shown.push(review.label),
  } as unknown as FeatureKit;
  const links = createCommitLinks(kit, (link, reason) =>
    elsewhere.push([link, reason].filter(Boolean).join(" ")),
  );
  return {
    kit,
    links,
    shown,
    elsewhere,
    menus,
    status: () => state.status,
    timeOut: () => timers.splice(0).forEach((run) => run()),
    move: () => {
      state.selection = { kind: "thread", id: `${state.selection.id}+` };
    },
    /** Answers a request that was made, else nothing. */
    answer: async (key: string, value: unknown) => {
      const request = asked.get(key);
      asked.delete(key);
      if (value instanceof Error) request?.reject(value);
      else request?.resolve(value as never);
      await landed();
    },
  };
}

const steps = (name: string) => [`${name} clicked`, `${name} resolved`, `${name} read`];

/** Every order of what happens to two links and one move that keeps each link's own steps in line. */
function* orders(left: ReadonlyArray<ReadonlyArray<string>>): Generator<string[]> {
  if (left.every((each) => each.length === 0)) return void (yield []);
  for (const [at, each] of left.entries()) {
    if (each.length === 0) continue;
    const rest = left.map((other, index) => (index === at ? other.slice(1) : other));
    for (const order of orders(rest)) yield [each[0]!, ...order];
  }
}

describe("createCommitLinks", () => {
  it("shows a commit only to a user who still waits for it, in every order of events", async () => {
    let tried = 0;
    for (const order of orders([steps("a"), steps("b"), ["moved"]])) {
      const { links, shown, elsewhere, move, answer, status } = client();
      for (const event of order) {
        const [name, what] = event.split(" ") as [string, string | undefined];
        const sha = name.repeat(7);
        if (what === undefined) {
          move();
          links.sync();
        } else if (what === "clicked") links.follow(url(name));
        else if (what === "resolved") await answer(`link ${url(name)}`, { sha });
        else {
          const read = { commit: { sha, subject: "" }, diff: { diff: "", files: [] } };
          await answer(`diff ${sha}`, read);
        }
      }
      // Wanted when neither another click nor the move came between its click and its diff.
      const wanted = order
        .filter((event) => event.endsWith(" read"))
        .map((event) => event[0]!)
        .filter((name) =>
          order
            .slice(order.indexOf(`${name} clicked`) + 1, order.indexOf(`${name} read`))
            .every((event) => event !== "moved" && !event.endsWith("clicked")),
        );
      expect(shown, order.join(", ")).toEqual(wanted.map((name) => `commit ${name.repeat(7)}`));
      expect(elsewhere).toEqual([]);
      expect(status()).not.toContain("Looking");
      tried += 1;
    }
    expect(tried).toBe(140);
  });

  it("hands a link the MC does not answer for, or knows nothing of, to where links go", async () => {
    const { links, elsewhere, timeOut, answer, shown } = client();
    links.follow(url("a"));
    timeOut();
    expect(elsewhere).toEqual([`${url("a")} No answer about that commit.`]);
    await answer(`link ${url("a")}`, { sha: "aaaaaaa" });
    links.follow(url("b"));
    await answer(`link ${url("b")}`, null);
    links.follow(url("c"));
    await answer(`link ${url("c")}`, new Error("The checkout is gone."));
    expect(elsewhere.slice(1)).toEqual([url("b"), `${url("c")} The checkout is gone.`]);
    expect(shown).toEqual([]);
  });
});

describe("pickCommit", () => {
  const none = { commits: [], truncated: false, baseRef: null };

  it("lists the commits only over what the user asked from", async () => {
    const { kit, menus, move, answer } = client();
    void pickCommit(kit);
    move();
    await answer("commits", none);
    expect(menus).toEqual([]);
    void pickCommit(kit);
    await answer("commits", none);
    // No commit of its own: the other diffs are still offered.
    expect(menus).toEqual(["review · no commits"]);
  });

  it("says why the commits cannot be listed", async () => {
    const { kit, menus, status, answer } = client();
    void pickCommit(kit);
    await answer("commits", new Error("not a repository"));
    expect(menus).toEqual([]);
    expect(status()).toBe("Could not list the commits: not a repository");
  });
});
