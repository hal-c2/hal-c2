import { describe, expect, test } from "bun:test";
import type { ThreadPullRequestLink } from "@hal-c2/contracts";

import type { PickRequest, PickUpdate } from "../composerState.ts";
import type { FeatureKit } from "./kit.ts";
import { linkKey } from "./linkedPullRequests.ts";
import { newsText, pullRequestNews, withKind } from "./pullRequestNews.ts";
import { pullRequestThreads } from "./pullRequestThreads.ts";
import { threadPullRequests } from "./threadPullRequests.ts";

const link = (over: object = {}) =>
  ({
    host: "github.com",
    repository: "acme/shop",
    number: 42,
    url: "https://github.com/acme/shop/pull/42",
    source: "manual",
    snapshot: { state: "open", title: "Add tax" },
    ...over,
  }) as unknown as ThreadPullRequestLink;
const TARGET = {
  host: "github.com",
  repository: "acme/shop",
  number: 42,
  url: "https://github.com/acme/shop/pull/42",
};
const ALL = ["reviews", "comments", "checks", "conflicts", "merge_queue", "merged", "closed"];

/** Thread t1 with `links` as the MC lists it; the test presses the menus' rows. */
function setup(links: ThreadPullRequestLink[], over: object = {}) {
  const row = { id: "t1", title: "Fix checkout", pullRequests: links, ...over };
  const state = {
    selection: { kind: "thread", id: "t1" } as { kind: string; id: string } | null,
    detail: null,
    shell: { threads: [row] },
  };
  const calls: unknown[][] = [];
  const statuses: string[] = [];
  let menu: PickRequest | null = null;
  let menus = 0;
  let submit: ((text: string) => void) | null = null;
  let refusal: string | null = null;
  let mode = "nav";
  let gate: Promise<void> = Promise.resolve();
  const call =
    (name: string) =>
    async (...args: unknown[]) => {
      calls.push([name, ...args]);
      await gate;
      if (refusal) throw new Error(refusal);
    };
  const kit = {
    client: {
      watchPullRequest: call("watch"),
      linkPullRequest: call("link"),
      unlinkPullRequest: call("unlink"),
    },
    store: { getState: () => state },
    state: { get: () => null },
    mode: () => mode,
    status: (text: string) => void statuses.push(text),
    track: (promise: Promise<unknown>) => promise,
    copy: () => true,
    ask: (field: { onSubmit: (text: string) => void }) => {
      submit = field.onSubmit;
    },
    menu: (request: PickRequest) => {
      menu = request;
      menus += 1;
      return (update: PickUpdate) => {
        if (menu) menu = { ...menu, ...update };
      };
    },
  } as unknown as FeatureKit;
  const threads = pullRequestThreads(
    kit,
    () => {},
    (error) => (error as Error).message,
  );
  const news = pullRequestNews(kit, threads);
  const settle = () => new Promise<void>((resolve) => setImmediate(resolve));
  return {
    calls,
    statuses,
    state,
    ...threadPullRequests(kit, threads, news),
    menus: () => menus,
    rows: () => menu!.options.map(({ label }) => label),
    press: async (label: string) => {
      const { onChoose, onClose, options } = menu!;
      const chosen = options.find((option) => option.label === label)!;
      onClose?.();
      onChoose(chosen.value);
      await settle();
    },
    /** The thread's row as the MC sends it next. */
    publish: (next: ThreadPullRequestLink[]) => {
      row.pullRequests = next;
      news.sync();
    },
    type: async (text: string) => {
      submit!(text);
      await settle();
    },
    refuse: (text: string) => {
      refusal = text;
    },
    hold: () => {
      let release!: () => void;
      gate = new Promise((resolve) => {
        release = resolve;
      });
      return async () => {
        release();
        await settle();
      };
    },
    goTo: (next: string) => {
      mode = next;
    },
  };
}

const newsMenu = async (at: ReturnType<typeof setup>) => {
  at.open(linkKey(link()));
  await at.press("What wakes this thread…");
};

describe("one kind of news on or off", () => {
  const every = { notify: ALL, notifyPassing: false } as Parameters<typeof withKind>[0];

  test("keeps the others, and checks that pass go with checks", () => {
    expect(withKind(every, "comments", false).notify as string[]).toEqual(
      ALL.filter((kind) => kind !== "comments"),
    );
    const none = { notify: [], notifyPassing: false };
    expect(withKind(none, "passing", true)).toEqual({ notify: ["checks"], notifyPassing: true });
    const passing = { ...every, notifyPassing: true };
    expect(withKind(passing, "checks", false).notifyPassing).toBe(false);
    expect(withKind(passing, "passing", false)).toEqual(every);
  });

  test("is said in words", () => {
    expect(newsText(every)).toBe("All its news wakes this thread.");
    expect(newsText({ notify: [], notifyPassing: false })).toBe(
      "None of its news wakes this thread.",
    );
    expect(newsText({ notify: ["checks", "merged"], notifyPassing: true })).toBe(
      "Woken by: checks, merged.",
    );
  });
});

describe("the menu of what wakes a thread", () => {
  test("two choices in a row both count before the thread's row brings the first", async () => {
    const at = setup([link()]);
    await newsMenu(at);
    await at.press("[x] Comments");
    expect(at.rows()).toContain("[ ] Comments");
    await at.press("[x] Closed");
    expect(at.calls.at(-1)).toEqual([
      "watch",
      "t1",
      TARGET,
      {
        notify: ALL.filter((kind) => kind !== "comments" && kind !== "closed"),
        notifyPassing: false,
      },
    ]);
  });

  test("a choice goes over what another client changed meanwhile", async () => {
    const at = setup([link()]);
    await newsMenu(at);
    at.publish([link({ notify: ["checks", "merged"] })]);
    expect(at.rows()).toContain("[ ] Reviews");
    await at.press("[x] Merged");
    expect(at.calls.at(-1)?.[3]).toEqual({ notify: ["checks"], notifyPassing: false });
  });

  test("a refused choice is not shown as taken", async () => {
    const at = setup([link()]);
    await newsMenu(at);
    at.refuse("the MC is busy");
    await at.press("[x] Comments");
    expect(at.statuses.at(-1)).toContain("the MC is busy");
    await newsMenu(at);
    expect(at.rows()).toContain("[x] Comments");
  });

  test("does not open again over what the user went on to", async () => {
    const at = setup([link()]);
    await newsMenu(at);
    const opened = at.menus();
    const answer = at.hold();
    await at.press("[x] Comments");
    at.goTo("composer");
    await answer();
    expect(at.calls).toHaveLength(1);
    expect(at.menus()).toBe(opened);
  });

  test("an unlinked one is not watched again, nor one of a thread put away", async () => {
    const gone = setup([link({ notify: [] })]);
    await newsMenu(gone);
    gone.publish([]);
    await gone.press("[ ] Reviews");
    expect(gone.calls).toEqual([]);
    expect(gone.statuses.at(-1)).toBe("#42 is no longer linked.");

    const settled = setup([link({ notify: ["merged"] })], { settledOverride: "settled" });
    await newsMenu(settled);
    await settled.press("[ ] Reviews");
    expect(settled.calls).toEqual([]);
    // It can still be turned off.
    await newsMenu(settled);
    await settled.press("[x] Merged");
    expect(settled.calls.at(-1)?.[3]).toEqual({ notify: [], notifyPassing: false });
  });

  test("a watch the MC ended itself shows as off", async () => {
    const at = setup([link({ accessRefused: true })]);
    await newsMenu(at);
    expect(at.rows().every((label) => label.startsWith("[ ]"))).toBe(true);
  });
});

describe("a thread's pull requests", () => {
  test("the same number of another host or repository is its own row and menu", async () => {
    const other = link({
      host: "git.example.org",
      url: "https://git.example.org/acme/shop/pull/42",
    });
    const at = setup([link(), other]);
    at.open(linkKey(other));
    await at.press("Unlink from this thread");
    expect(at.calls).toEqual([["unlink", "t1", { ...TARGET, host: other.host, url: other.url }]]);
  });

  test("a layer taken off its stack is not offered, and a merged one has no news", async () => {
    const at = setup([
      link({ source: "stack-dismissed" }),
      link({ number: 43, snapshot: { state: "merged", title: "Done\u001b[31m" } }),
    ]);
    at.open();
    expect(at.rows()).toEqual(["#43 Done", "Link a pull request…"]);
    await at.press("#43 Done");
    expect(at.rows()).not.toContain("What wakes this thread…");
  });

  test("an address links to the thread it was asked for", async () => {
    const at = setup([]);
    at.open();
    await at.press("Link a pull request…");
    at.state.selection = { kind: "thread", id: "t2" };
    await at.type("https://github.com/acme/shop/pull/42/files");
    expect(at.calls).toEqual([["link", "t1", TARGET]]);
    await at.type("not an address");
    expect(at.calls).toHaveLength(1);
    expect(at.statuses.at(-1)).toBe("That is not the web address of a pull request.");
  });
});
