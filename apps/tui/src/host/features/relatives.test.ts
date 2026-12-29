import { expect, it } from "bun:test";

import { threadKey } from "../sidebarState.ts";
import type { PickRequest, PickUpdate } from "../composerState.ts";
import type { FeatureKit } from "./kit.ts";
import { createRelativesFeature } from "./relatives.ts";

const thread = (id: string, over: object = {}) => ({
  id,
  title: id,
  projectId: "p1",
  archivedAt: null,
  createdAt: "2026-01-01T00:00:00.000Z",
  ...over,
});
const childOf = (parentThreadId: string, relationshipToParent = "fork", more: object = {}) => ({
  lineage: { relationshipToParent, parentThreadId, ...more },
});

function setup(threads: object[], left = 0) {
  const shell = () => ({
    threads,
    settledLeftOut: left > 0 ? [{ projectId: "p1", plugin: false, count: left }] : [],
  });
  const seen = {
    statuses: [] as string[],
    menus: [] as PickRequest[],
    updates: [] as Parameters<PickUpdate>[0][],
    opened: [] as unknown[],
    asked: [] as unknown[],
  };
  let answer: () => Promise<ReadonlyArray<string>> = async () => [];
  const feature = createRelativesFeature({
    client: {
      readSettledThreads: (ask: unknown) => {
        seen.asked.push(ask);
        return answer();
      },
    },
    store: { getState: () => ({ selection: { kind: "thread", id: "plan" }, shell: shell() }) },
    status: (text: string) => seen.statuses.push(text),
    attempt: () => (text: string) => seen.statuses.push(text),
    track: (promise: Promise<unknown>) => promise,
    textWidth: () => 40,
    dispatch: (action: string, payload: unknown) => seen.opened.push([action, payload]),
    menu: (request: PickRequest): PickUpdate => {
      seen.menus.push(request);
      return (next) => void seen.updates.push(next);
    },
  } as unknown as FeatureKit);
  return {
    seen,
    feature,
    offered: () => feature.commands!().length,
    open: () => {
      feature.dispatch("thread.relatives", { key: threadKey("plan") });
      return seen.menus.at(-1)!;
    },
    answers: (next: typeof answer) => (answer = next),
    settle: () => new Promise<void>((resolve) => setImmediate(resolve)),
  };
}

it("lists the source, then what was made from the thread, the newest first", () => {
  const { seen, open } = setup([
    thread("plan", childOf("root")),
    thread("old fork", { ...childOf("plan"), settledOverride: "settled" }),
    thread("tests", {
      ...childOf("plan", "subagent"),
      createdAt: "2026-01-03T00:00:00.000Z",
      session: { activeTurnId: "run" },
    }),
    thread("aside", {
      ...childOf("plan", "fork", { sideChat: true }),
      createdAt: "2026-01-02T00:00:00.000Z",
    }),
    thread("archived", { ...childOf("plan"), archivedAt: "2026-01-04T00:00:00.000Z" }),
    thread("grandchild", childOf("old fork")),
    thread("root"),
  ]);
  const menu = open();
  expect(menu.options.map(({ label, description }) => [label, description])).toEqual([
    ["root", "This thread is its fork"],
    ["tests", "Subagent · working"],
    ["aside", "Side chat"],
    ["old fork", "Fork · settled"],
  ]);
  menu.onChoose("tests");
  expect(seen.opened).toEqual([["thread.open", { key: threadKey("tests") }]]);
});

it("says that a thread is gone instead of opening another", () => {
  const threads = [thread("plan"), thread("fork", childOf("plan"))];
  const { seen, open } = setup(threads);
  const menu = open();
  threads.pop();
  menu.onChoose("fork");
  expect(seen.opened).toEqual([]);
  expect(seen.statuses).toEqual(["That thread is not listed any more."]);
});

it("is offered only when there is something to list", () => {
  expect(setup([thread("plan"), thread("other")]).offered()).toBe(0);
  expect(setup([thread("plan"), thread("fork", childOf("plan"))]).offered()).toBe(1);
  expect(setup([thread("plan")], 3).offered()).toBe(1);
});

it("reads older settled threads when asked, and says why it could not", async () => {
  const threads = [thread("plan")];
  const { seen, open, answers, settle } = setup(threads, 3);
  open().onChoose("__older__");
  expect(seen.asked).toEqual([{ projectIds: ["p1"], plugin: false, limit: 25 }]);
  expect(seen.menus.at(-1)).toMatchObject({ status: "loading", options: [] });
  threads.push(thread("found", childOf("plan")));
  await settle();
  expect(seen.updates.at(-1)!.options.map(({ value }) => value)).toEqual(["found", "__older__"]);

  answers(() => Promise.reject(new Error("no\u001b[2J answer")));
  open().onChoose("__older__");
  await settle();
  expect(seen.updates.at(-1)!.options.map(({ value }) => value)).toEqual(["found", "__older__"]);
  expect(seen.statuses.at(-1)).toMatch(/^Older settled threads could not be read: no.* answer$/);
  expect(seen.statuses.at(-1)).not.toContain("\u001b");
});
