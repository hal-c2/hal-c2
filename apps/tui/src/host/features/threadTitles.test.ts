import { expect, it } from "bun:test";

import type { PickRequest } from "../composerState.ts";
import type { FeatureKit } from "./kit.ts";
import { createThreadTitlesFeature } from "./threadTitles.ts";

interface Row {
  id: string;
  title: string;
  projectId: string;
  titleRegeneration: { requestId: string } | null;
  titleFailed?: { requestId: string };
  [field: string]: unknown;
}

const row = (id: string, over: object = {}): Row => ({
  id,
  title: `Thread ${id}`,
  projectId: "p-desk",
  updatedAt: "2026-12-29T10:00:00.000Z",
  archivedAt: null,
  titleRegeneration: null,
  ...over,
});

/** "desk" is this machine and "laptop" another; `able` are the ones that make titles anew. */
function setup(rows: Row[], able = ["desk", "laptop"], refusals: Record<string, string> = {}) {
  let threads = rows;
  const shellOf = () => ({
    projects: [
      { id: "p-desk", title: "shop" },
      { id: "p-laptop", title: "docs", machineId: "laptop" },
    ],
    threads,
  });
  const state = { selection: { kind: "thread", id: rows[0]!.id }, shell: shellOf() };
  const statuses: string[] = [];
  const menus: PickRequest[] = [];
  const waits: Array<() => void> = [];
  const asked: Array<[string, string]> = [];
  const settings = { offline: false };
  const kit = {
    client: {
      regenerateThreadTitle: async (id: string, requestId: string) => {
        asked.push([id, requestId]);
        if (refusals[id]) throw new Error(refusals[id]);
      },
    },
    facts: {
      machine: (id: string | undefined) => ({ id: id ?? "desk" }),
      can: (machine: { id: string }, capability: string) =>
        capability === "threadTitleRegeneration" && able.includes(machine.id),
    },
    offline: () => settings.offline,
    store: { getState: () => state },
    status: (text: string) => statuses.push(text),
    attempt: () => (text: string) => statuses.push(text),
    track: (promise: Promise<unknown>) => promise,
    menu: (request: PickRequest) => void menus.push(request),
    textWidth: () => 60,
    after: (_ms: number, run: () => void) => (waits.push(run), () => {}),
  } as unknown as FeatureKit;
  const feature = createThreadTitlesFeature(kit);
  const change = (...patches: Array<Partial<Row> & { id: string }>) => {
    threads = threads.map((thread) => ({
      ...thread,
      ...patches.find((patch) => patch.id === thread.id),
    }));
    state.shell = shellOf();
    feature.sync!();
  };
  return {
    feature,
    state,
    statuses,
    menus,
    waits,
    asked,
    settings,
    change,
    remove: (id: string) => {
      threads = threads.filter((thread) => thread.id !== id);
      change();
    },
    /** The MC takes the request for `id` on, then is done with it. */
    make: (id: string, title?: string) => {
      const requestId = asked.findLast(([thread]) => thread === id)![1];
      change({ id, titleRegeneration: { requestId } });
      change({ id, titleRegeneration: null, ...(title === undefined ? {} : { title }) });
    },
    one: (id = rows[0]!.id) => feature.dispatch("thread.title.regenerate", { key: id }),
    several: (...ids: string[]) => {
      feature.dispatch("thread.titles.regenerate", undefined);
      for (const id of ids) menus.at(-1)!.onChoose(id);
    },
    settle: () => new Promise<void>((resolve) => setImmediate(resolve)),
  };
}

it("says what a title became, that it stayed, or why it was not made", async () => {
  const titles = setup([row("a"), row("b"), row("c")], undefined, { c: "No\u001b[31m messages." });
  titles.one("a");
  expect(titles.statuses).toEqual(["Regenerating the title of “Thread a”…"]);
  await titles.settle();
  titles.make("a", "Tax\u001b[31m rounding");
  expect(titles.statuses.at(-1)).toMatch(/^Title is now “Tax.* rounding”\.$/);
  expect(titles.statuses.at(-1)).not.toContain("\u001b");

  titles.one("b");
  await titles.settle();
  titles.make("b");
  expect(titles.statuses.at(-1)).toBe("Title unchanged: “Thread b”.");
  // Heard already: neither the wait nor a later rename says anything more.
  const said = titles.statuses.length;
  titles.waits.forEach((run) => run());
  titles.change({ id: "b", title: "Mine" });
  expect(titles.statuses.length).toBe(said);

  titles.one("c");
  await titles.settle();
  expect(titles.statuses.at(-1)).toMatch(/^Failed to regenerate thread title: No.* messages\.$/);
  expect(titles.statuses.at(-1)).not.toContain("\u001b");
});

it("tells a title that could not be made from one that was kept, by its own request", async () => {
  const titles = setup([row("a"), row("b")]);
  titles.several("a", "b", "__regenerate__");
  await titles.settle();
  const [[, first], [, second]] = titles.asked as [[string, string], [string, string]];
  titles.change({ id: "a", titleRegeneration: { requestId: first } });
  titles.change({ id: "b", titleRegeneration: { requestId: second } });
  titles.change({ id: "a", titleRegeneration: null, titleFailed: { requestId: first } });
  // What is left of somebody else's request says nothing of this one.
  titles.change({ id: "b", titleRegeneration: null, titleFailed: { requestId: "theirs" } });
  expect(titles.statuses.at(-1)).toBe(
    "Failed to regenerate 1 of 2 thread titles, 1 unchanged: the MC could not make one",
  );
});

it("waits while the title is being made, and gives up on one that never said so", async () => {
  const titles = setup([row("a"), row("b")]);
  titles.one("a");
  await titles.settle();
  const [, requestId] = titles.asked[0]!;
  titles.change({ id: "a", titleRegeneration: { requestId } });
  titles.waits[0]!();
  // Asked for again while it is made: nothing more is sent.
  titles.one("a");
  expect(titles.asked.length).toBe(1);
  expect(titles.statuses.at(-1)).toBe("The title of “Thread a” is already being made.");
  titles.change({ id: "a", title: "New", titleRegeneration: null });
  expect(titles.statuses.at(-1)).toBe("Title is now “New”.");

  // Its mark never came by.
  titles.one("b");
  await titles.settle();
  titles.waits[1]!();
  expect(titles.statuses.at(-1)).toBe("Title unchanged: “Thread b”.");
});

it("says one thing for several threads, on two machines, once the last is done", async () => {
  const titles = setup([row("a"), row("b", { projectId: "p-laptop" }), row("c"), row("d")]);
  // Taken in twice is out again.
  titles.several("a", "b", "c", "d", "d");
  expect(titles.menus.at(-1)!.options.map(({ label, checked }) => [label, checked])).toEqual([
    ["Regenerate 3 of them", undefined],
    ["Thread a", true],
    ["Thread b", true],
    ["Thread c", true],
    ["Thread d", false],
  ]);
  titles.menus.at(-1)!.onChoose("__regenerate__");
  await titles.settle();
  expect(titles.asked.map(([id]) => id)).toEqual(["a", "b", "c"]);
  titles.make("a", "One");
  titles.make("b");
  expect(titles.statuses).toEqual(["Regenerating 3 thread titles…"]);
  titles.remove("c");
  expect(titles.statuses.at(-1)).toBe(
    "Failed to regenerate 1 of 3 thread titles, 1 renamed, 1 unchanged: the thread is no longer listed",
  );
});

it("sums up several that all failed, and several that went well", async () => {
  const refused = setup([row("a"), row("b")], undefined, { a: "No provider.", b: "No provider." });
  refused.several("a", "b");
  refused.menus.at(-1)!.onChoose("__regenerate__");
  await refused.settle();
  expect(refused.statuses.slice(1)).toEqual([
    "Failed to regenerate 2 of 2 thread titles: No provider.",
  ]);

  const fine = setup([row("a"), row("b")]);
  fine.several("a", "b");
  fine.menus.at(-1)!.onChoose("__regenerate__");
  await fine.settle();
  fine.make("a", "One");
  fine.make("b", "Two");
  expect(fine.statuses.at(-1)).toBe("Regenerated 2 thread titles: 2 renamed.");
});

it("leaves out what a machine cannot do, and asks nothing while offline", async () => {
  const titles = setup(
    [
      row("a"),
      row("b", { projectId: "p-laptop" }),
      row("c", { projectId: "p-laptop", titleRegeneration: { requestId: "theirs" } }),
      row("d", { projectId: "p-laptop", archivedAt: "2026-12-28T10:00:00.000Z" }),
      row("e", { projectId: "p-laptop", lineage: { relationshipToParent: "subagent" } }),
    ],
    ["laptop"],
  );
  expect(titles.feature.commands!().map(({ id }) => id)).toEqual(["regenerate-titles"]);
  titles.one("a");
  expect(titles.statuses.at(-1)).toBe("The thread's machine does not make titles anew.");
  titles.several("b");
  expect(titles.menus[0]!.options.map(({ value }) => value)).toEqual(["__regenerate__", "b"]);
  // It is made anew from another device while the list is open.
  titles.change({ id: "b", titleRegeneration: { requestId: "theirs" } });
  titles.menus.at(-1)!.onChoose("__regenerate__");
  expect(titles.statuses.at(-1)).toBe("Those titles are being made already.");
  titles.change({ id: "b", titleRegeneration: null });
  titles.settings.offline = true;
  titles.one("b");
  expect(titles.statuses.at(-1)).toBe("Titles not regenerated: the environment is offline.");
  expect(titles.asked).toEqual([]);
});
