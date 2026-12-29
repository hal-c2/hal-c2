import { describe, expect, jest, test } from "bun:test";
import type { ThreadWait } from "./spaceAgentLine.ts";
import type { SpacePresenceViewer } from "@hal-c2/contracts";
import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";

import type { AskSpec } from "./askState.ts";
import type { PickRequest } from "./composerState.ts";
import { memoryMutedThreads } from "./mutedThreads.ts";
import {
  createSpaceController,
  imageTypeOf,
  type SpaceControllerOptions,
  refusalText,
  type TuiSpaceRow,
  type TuiSpaceState,
} from "./spaceState.ts";

const at = "2026-07-15T12:00:00.000Z";
const user = { type: "user" } as const;

const space = (id: string, name: string) =>
  ["space", id, { id, name, createdAt: at, updatedAt: at }] as const;
const page = (id: string, title: string, fields: Record<string, unknown> = {}) =>
  [
    "page",
    id,
    {
      id,
      spaceId: "s1",
      title,
      parentPageId: null,
      sourceThreadId: null,
      trashedAt: null,
      createdAt: at,
      updatedAt: at,
      ...fields,
    },
  ] as const;
const block = (id: string, pageId: string, text: string, order: string) =>
  [
    "block",
    id,
    {
      id,
      pageId,
      kind: "paragraph",
      text,
      checked: false,
      linkedPageId: null,
      order,
      createdBy: user,
      updatedBy: user,
      createdAt: at,
      updatedAt: at,
    },
  ] as const;

const snapshot = (
  offset: number,
  rows: ReadonlyArray<readonly [string, string, Record<string, unknown>]>,
): EntityStreamFrame => ({ type: "snapshot", part: 0, done: true, offset, rows });

const events = (
  ...list: Array<readonly [number, string, string, Record<string, unknown>]>
): EntityStreamFrame => ({
  type: "events",
  events: list.map(([seq, kind, id, patch]) => [seq, kind, id, patch as never, 0] as const),
});

const PNG = Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

/** A controller on a client whose streams and replies the test drives by hand. */
function setup(origin?: string, extra: Partial<SpaceControllerOptions> = {}) {
  const streams = new Map<string, Array<(frame: EntityStreamFrame) => void>>();
  const replies = new Map<string, Array<(value: unknown) => void>>();
  const refusals = new Map<string, Array<(error: unknown) => void>>();
  const calls: Array<{ method: string; payload: unknown }> = [];
  const statuses: string[] = [];
  const menus: PickRequest[] = [];
  const opened: string[] = [];
  const fetched: string[] = [];
  const onPage = new Set<string>();
  const tellPage: Array<(viewers: ReadonlyArray<SpacePresenceViewer>) => void> = [];
  const asks: AskSpec[] = [];
  const uploads = { fails: false, sent: 0 };
  const lists = { fails: false };
  // What `space.files.list` answers for every project, unless a test answers it by hand.
  const projectFiles = { byHand: false, paths: [] as string[] };
  let state: TuiSpaceState | null = null;
  const controller = createSpaceController({
    client: {
      mcCall: <T>(method: string, payload: unknown) => {
        calls.push({ method, payload });
        if (method === "space.list") {
          if (lists.fails) return Promise.reject(new Error("The connection to the MC was lost."));
          return Promise.resolve({ spaces: [] } as T);
        }
        if (method === "space.page.agentTarget") return Promise.resolve({ projectId: "p1" } as T);
        if (method === "space.files.list" && !projectFiles.byHand) {
          const files = projectFiles.paths.map((relativePath) => ({
            relativePath,
            kind: "page",
            page: null,
          }));
          return Promise.resolve({ config: "default", files, spaceId: null } as T);
        }
        return new Promise<T>((resolve, reject) => {
          const waiting = replies.get(method) ?? [];
          waiting.push(resolve as (value: unknown) => void);
          replies.set(method, waiting);
          const failing = refusals.get(method) ?? [];
          failing.push(reject);
          refusals.set(method, failing);
        });
      },
      subscribeMcStream: (stream, onFrame) => {
        const list = streams.get(stream) ?? [];
        list.push(onFrame);
        streams.set(stream, list);
        return () => {};
      },
      getAttachmentImage: async (_id, url) => {
        fetched.push(url);
        return null;
      },
      subscribeSpacePresence: (_spaceId, pageId, onViewers) => {
        onPage.add(pageId);
        tellPage.push(onViewers);
        return () => {
          onPage.delete(pageId);
        };
      },
      uploadToMc: async () => {
        if (uploads.fails) throw new Error("The MC refused the upload (413).");
        uploads.sent += 1;
      },
    },
    readLocalBytes: async () => PNG,
    height: () => 30,
    width: () => 80,
    setOpen: () => {},
    publish: (next) => {
      state = next;
    },
    status: (text) => statuses.push(text),
    ask: (spec) => asks.push(spec),
    menu: (spec) => menus.push(spec),
    threads: () => [{ id: "t1", title: "Work" }],
    projects: () => [{ id: "p1", title: "shop" }],
    openThread: (threadId) => opened.push(threadId),
    ...(origin ? { origin } : {}),
    ...extra,
  });
  /** Send a frame on `stream`; `subscription` picks an older follow of the same stream. */
  const send = (stream: string, frame: EntityStreamFrame, subscription = -1) =>
    streams.get(stream)!.at(subscription)!(frame);
  const reply = (method: string, value: unknown) => {
    refusals.get(method)!.shift();
    replies.get(method)!.shift()!(value);
  };
  const refuse = (method: string, error: unknown) => {
    replies.get(method)!.shift();
    refusals.get(method)!.shift()!(error);
  };
  const view = () => state!;
  const texts = (kind: TuiSpaceRow["kind"]) =>
    view()
      .rows.filter((row) => row.kind === kind && row.first)
      .map((row) => row.text.slice(2).trim());
  const select = (key: string) => controller.dispatch("space.select", { key });
  return {
    controller,
    send,
    reply,
    refuse,
    view,
    texts,
    select,
    calls,
    statuses,
    menus,
    asks,
    uploads,
    lists,
    projectFiles,
    streams,
    opened,
    fetched,
    onPage,
    tellPage,
  };
}

/** Open the Spaces, and the Space s1 ("Research") with its pages. */
function inResearch(
  rows: ReadonlyArray<readonly [string, string, Record<string, unknown>]>,
  origin?: string,
  extra: Partial<SpaceControllerOptions> = {},
) {
  const t = setup(origin, extra);
  t.controller.dispatch("space.open", {});
  t.send("spaces", snapshot(1, [space("s1", "Research")]));
  t.select("space:s1");
  t.controller.dispatch("space.activate", {});
  t.send("space:s1", snapshot(10, rows));
  return t;
}

describe("the Space's stream", () => {
  test("an event the pane already holds, replayed after a resume, does not undo a later one", () => {
    const t = inResearch([page("p1", "Roadmap"), page("p2", "Ideas")]);
    t.send("space:s1", events([11, "page", "p1", { d: true }]));
    expect(t.texts("page")).toEqual(["Ideas"]);
    // A resumed subscription replays from an older offset: the page it made comes again.
    t.send("space:s1", events([9, "page", "p1", { s: page("p1", "Roadmap")[2] }]));
    expect(t.texts("page")).toEqual(["Ideas"]);
    t.send("space:s1", events([12, "page", "p2", { s: { title: "Plans" } }]));
    expect(t.texts("page")).toEqual(["Plans"]);
  });

  test("a fresh snapshot after a reconnection replaces what was held", () => {
    const t = inResearch([page("p1", "Roadmap"), page("p2", "Ideas")]);
    // While the client was away, Ideas was deleted for good and Notes made.
    t.send("space:s1", snapshot(20, [page("p1", "Roadmap"), page("p3", "Notes")]));
    expect(t.texts("page")).toEqual(["Roadmap", "Notes"]);
  });

  test("a page deleted while open steps back to the tree, the selection on a page still there", () => {
    const t = inResearch([
      page("p1", "Roadmap"),
      page("p2", "Ideas"),
      block("b1", "p2", "Ship it", "i"),
    ]);
    t.select("page:p2");
    t.controller.dispatch("space.activate", {});
    expect(t.view().view).toBe("page");
    expect(t.texts("block")).toEqual(["Ship it"]);
    t.send("space:s1", events([11, "page", "p2", { d: true }], [12, "block", "b1", { d: true }]));
    expect(t.view().view).toBe("pages");
    expect(t.view().rows.find((row) => row.selected)?.key).toBe("page:p1");
  });

  test("the open Space deleted elsewhere steps back to the Spaces", () => {
    const t = inResearch([]);
    t.send("spaces", events([2, "space", "s1", { d: true }]));
    expect(t.view().view).toBe("spaces");
    expect(t.statuses.at(-1)).toBe("The Space was deleted.");
  });

  test("frames of a Space the pane left do not reach the one it opened", () => {
    const t = inResearch([page("p1", "Roadmap")]);
    t.send("spaces", events([2, "space", "s2", { s: space("s2", "Lab")[2] }]));
    t.controller.dispatch("space.back", {});
    t.select("space:s2");
    t.controller.dispatch("space.activate", {});
    t.send("space:s2", snapshot(3, [["page", "q1", { ...page("q1", "Bench")[2], spaceId: "s2" }]]));
    // The old follow of Research still delivers a frame: it is dropped.
    t.send("space:s1", events([11, "page", "p9", { s: page("p9", "Stray")[2] }]), 0);
    expect(t.view().title).toBe("space · Lab");
    expect(t.texts("page")).toEqual(["Bench"]);
  });
});

describe("who else is on the page", () => {
  const onRoadmap = () => {
    const t = inResearch([page("p1", "Roadmap")]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    return t;
  };

  test("the pages of a Space are not being on a page", () => {
    expect(inResearch([page("p1", "Roadmap")]).onPage.size).toBe(0);
  });

  test("a page deleted while open is left", () => {
    const t = onRoadmap();
    expect([...t.onPage]).toEqual(["p1"]);
    t.send("space:s1", events([11, "page", "p1", { d: true }]));
    expect(t.onPage.size).toBe(0);
  });

  test("the others on the page are told which block the user is at, and that they type in it", async () => {
    const t = inResearch([
      page("p1", "Roadmap"),
      block("b1", "p1", "Ship it", "i"),
      block("b2", "p1", "Later", "j"),
    ]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    const told = () => t.calls.filter(({ method }) => method === "space.presence.update");
    t.select("block:b2");
    expect(told()).toEqual([]);
    t.tellPage[0]!([{ type: "user", devices: ["Phone"] }]);
    const at = { spaceId: "s1", pageId: "p1", blockId: "b2" };
    expect(told().map(({ payload }) => payload)).toEqual([{ ...at, typing: false }]);
    t.reply("space.presence.update", {});
    await Bun.sleep(0);
    t.controller.dispatch("space.edit", {});
    expect(told()).toHaveLength(1);
    t.asks.at(-1)!.onEdit!();
    expect(told().at(-1)!.payload).toEqual({ ...at, typing: true });
    t.reply("space.presence.update", {});
    await Bun.sleep(0);
    t.asks.at(-1)!.onClose!();
    expect(told().at(-1)!.payload).toEqual({ ...at, typing: false });
  });

  test("closing the pane leaves the page and forgets who was on it", () => {
    const t = onRoadmap();
    t.tellPage[0]!([{ type: "user", devices: ["Phone"] }]);
    expect(t.view().viewers).toBe("Also here: Phone");
    t.controller.close();
    expect(t.onPage.size).toBe(0);
    expect(t.view().viewers).toBe("");
  });

  test("a lost connection forgets who was on the page until the MC says again", () => {
    const t = onRoadmap();
    t.tellPage[0]!([{ type: "user", devices: ["Phone"] }]);
    t.controller.connectionLost();
    expect(t.view().viewers).toBe("");
    expect([...t.onPage]).toEqual(["p1"]);
    t.tellPage[0]!([{ type: "user", devices: ["Laptop"] }]);
    expect(t.view().viewers).toBe("Also here: Laptop");
  });

  test("a late answer for a page the user left does not reach the next", () => {
    const t = onRoadmap();
    t.controller.dispatch("space.back", {});
    t.tellPage[0]!([{ type: "user", devices: ["Phone"] }]);
    expect(t.view().viewers).toBe("");
  });

  test("ending the client leaves the page", () => {
    const t = onRoadmap();
    t.controller.dispose();
    expect(t.onPage.size).toBe(0);
  });
});

const deck = (id: string, title: string, fields: Record<string, unknown> = {}) =>
  [
    "deck",
    id,
    { id, spaceId: "s1", title, trashedAt: null, createdAt: at, updatedAt: at, ...fields },
  ] as const;
const slide = (id: string, title: string, order: string, body = "") =>
  ["slide", id, { id, deckId: "d1", title, body, order, createdAt: at, updatedAt: at }] as const;

describe("the presenter", () => {
  const presenting = (rows: ReadonlyArray<readonly [string, string, Record<string, unknown>]>) => {
    const t = inResearch([deck("d1", "Pitch"), ...rows]);
    t.select("deck:d1");
    t.controller.dispatch("space.present", {});
    return t;
  };

  test("a slide longer than the pane scrolls, and the next slide starts at its top", () => {
    const body = Array.from({ length: 60 }, (_, line) => `line ${line}`).join("\n");
    const t = presenting([slide("a", "Intro", "a", body), slide("b", "Plan", "b")]);
    expect(t.view().rows[0]!.text).toBe("Intro");
    t.controller.dispatch("space.pageDown", {});
    expect(t.view().title).toBe("present · Pitch · 1 / 2");
    expect(t.view().rows[0]!.text).not.toBe("Intro");
    t.controller.dispatch("space.next", {});
    expect(t.view().title).toBe("present · Pitch · 2 / 2");
    expect(t.view().rows[0]!.text).toBe("Plan");
  });

  test("keys that would edit do nothing while a slide is on show", () => {
    const t = presenting([slide("a", "Intro", "a")]);
    const before = t.calls.length;
    for (const action of ["space.delete", "space.new", "space.edit", "space.restore"]) {
      expect(t.controller.dispatch(action, {})).toBe(true);
    }
    expect(t.calls.length).toBe(before);
    expect(t.view().view).toBe("present");
  });

  test("Spaces close from the presenter", () => {
    const t = presenting([slide("a", "Intro", "a")]);
    t.controller.dispatch("space.close", {});
    expect(t.view().open).toBe(false);
  });

  test("a deck deleted for good stops the presenter and leaves the deck", () => {
    const t = presenting([slide("a", "Intro", "a")]);
    t.send("space:s1", events([11, "deck", "d1", { d: true }], [12, "slide", "a", { d: true }]));
    expect(t.view().view).toBe("pages");
  });
});

describe("editing a slide on one line", () => {
  /** Opens the slide's body field, its title left alone, and gives what the field shows. */
  const bodyField = (body: string) => {
    const t = inResearch([deck("d1", "Pitch"), slide("a", "Intro", "a", body)]);
    t.select("deck:d1");
    t.controller.dispatch("space.activate", {});
    t.select("slide:a");
    t.controller.dispatch("space.edit", {});
    t.asks.at(-1)!.onSubmit("Intro");
    const field = t.asks.at(-1)!;
    expect(field.label).toContain("slide body");
    const sent = () => t.calls.filter((call) => call.method === "space.slide.update");
    // As the prompt answers: trimmed, unless the field asks for every space.
    const submit = (text: string) => field.onSubmit(field.untrimmed ? text : text.trim());
    return { value: field.value!, submit, sent };
  };

  // Each is ambiguous to a field that writes a line break as " / ".
  const bodies = [
    "Either / or",
    "ends with /\nthen more",
    "first\n/ starts with",
    "/ /",
    "C:\\new\\table",
    "two\n\nparagraphs",
    "trailing line\n",
    "\\",
    "\\\n",
  ];

  test.each(bodies)("%j comes back as written after an edit", (body) => {
    const field = bodyField(body);
    expect(field.value).not.toContain("\n");
    field.submit(`${field.value}!`);
    expect(field.sent()).toEqual([
      {
        method: "space.slide.update",
        payload: { spaceId: "s1", slideId: "a", body: `${body}!` },
      },
    ]);
  });

  test.each([...bodies, "  outer spaces  "])("%j left as it was sends nothing", (body) => {
    const field = bodyField(body);
    field.submit(field.value);
    expect(field.sent()).toEqual([]);
  });

  test("\\n typed in the field starts a new line, and any other backslash stays", () => {
    const field = bodyField("");
    field.submit("Up\\nDown \\o/");
    expect(field.sent().at(-1)?.payload).toMatchObject({ body: "Up\nDown \\o/" });
  });
});

describe("replies that come after the user moved on", () => {
  test("a new deck does not open once the user left the Space", async () => {
    const t = inResearch([page("p1", "Roadmap")]);
    t.select("page:p1");
    t.controller.dispatch("space.deckFromPage", {});
    t.controller.dispatch("space.back", {});
    t.reply("space.deck.createFromPage", { deck: deck("d1", "Roadmap")[2] });
    await t.controller.settled();
    expect(t.view().view).toBe("spaces");
  });

  test("a page written from a thread does not open once the user left the Space", async () => {
    const t = inResearch([]);
    t.controller.dispatch("space.fromThread", {});
    t.menus.at(-1)!.onChoose("t1");
    expect(t.statuses.at(-1)).toBe("Writing a page from “Work”…");
    t.controller.dispatch("space.back", {});
    t.reply("space.page.createFromThread", { page: page("p5", "Release plan")[2] });
    await t.controller.settled();
    expect(t.statuses.at(-1)).toBe("Wrote “Release plan”.");
    expect(t.view().view).toBe("spaces");
  });

  test("the same reply opens the page while the user is still in the Space", async () => {
    const t = inResearch([]);
    t.controller.dispatch("space.fromThread", {});
    t.menus.at(-1)!.onChoose("t1");
    t.send("space:s1", events([11, "page", "p5", { s: page("p5", "Release plan")[2] }]));
    t.reply("space.page.createFromThread", { page: page("p5", "Release plan")[2] });
    await t.controller.settled();
    expect(t.view().title).toBe("page · Release plan");
  });
});

describe("a page's history", () => {
  const version = (n: number, fields: Record<string, unknown> = {}) => ({
    version: n,
    at,
    author: user,
    threadTitle: null,
    restoredFromAt: null,
    ...fields,
  });
  const onRoadmap = (fields: Record<string, unknown> = {}) => {
    const t = inResearch([page("p1", "Roadmap", fields), block("b1", "p1", "Final", "a")]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.controller.dispatch("space.history", {});
    return t;
  };

  test("is asked for from the tree too, and going back lands on the page", async () => {
    const t = inResearch([page("p1", "Roadmap")]);
    t.select("page:p1");
    t.controller.dispatch("space.history", {});
    expect(t.view().title).toBe("history · Roadmap");
    t.reply("space.page.history", { versions: [version(2)], nextBefore: null });
    await t.controller.settled();
    t.controller.dispatch("space.back", {});
    expect(t.view().title).toBe("page · Roadmap");
  });

  test("loads more a stretch at a time", async () => {
    const t = onRoadmap();
    t.reply("space.page.history", { versions: [version(9), version(8)], nextBefore: 8 });
    await t.controller.settled();
    expect(t.texts("more")).toEqual(["Load more…"]);
    t.select("more:more");
    t.controller.dispatch("space.activate", {});
    t.reply("space.page.history", { versions: [version(7)], nextBefore: null });
    await t.controller.settled();
    expect(t.calls.at(-1)!.payload).toEqual(expect.objectContaining({ before: 8 }));
    expect(t.view().rows.filter((row) => row.kind === "version")).toHaveLength(3);
    expect(t.texts("more")).toEqual([]);
  });

  test("a reply for a history the user left is dropped", async () => {
    const t = onRoadmap();
    t.controller.dispatch("space.back", {});
    t.reply("space.page.history", { versions: [version(9)], nextBefore: null });
    await t.controller.settled();
    expect(t.view().view).toBe("page");
    t.controller.dispatch("space.history", {});
    expect(t.view().rows).toEqual([]);
    expect(t.view().message).toBe("Loading…");
  });

  test("a refresh asked for while one is in flight goes after it", async () => {
    const t = onRoadmap();
    t.controller.dispatch("space.history", {});
    expect(t.calls.filter((call) => call.method === "space.page.history")).toHaveLength(1);
    t.reply("space.page.history", { versions: [version(9)], nextBefore: null });
    await Promise.resolve();
    await Promise.resolve();
    t.reply("space.page.history", { versions: [version(10), version(9)], nextBefore: null });
    await t.controller.settled();
    expect(t.calls.filter((call) => call.method === "space.page.history")).toHaveLength(2);
    expect(t.view().rows.filter((row) => row.kind === "version")).toHaveLength(2);
  });

  test("a refresh past what the MC sends at once keeps the older versions", async () => {
    const t = onRoadmap();
    t.reply("space.page.history", { versions: [version(9), version(8)], nextBefore: 8 });
    await t.controller.settled();
    t.select("more:more");
    t.controller.dispatch("space.activate", {});
    t.reply("space.page.history", { versions: [version(7), version(6)], nextBefore: 6 });
    await t.controller.settled();
    t.controller.dispatch("space.history", {});
    t.reply("space.page.history", { versions: [version(10), version(9)], nextBefore: 9 });
    await t.controller.settled();
    const versions = t.view().rows.filter((row) => row.kind === "version");
    expect(versions.map((row) => row.key)).toEqual([
      "version:10",
      "version:9",
      "version:8",
      "version:7",
      "version:6",
    ]);
    expect(t.view().rows.some((row) => row.kind === "more")).toBe(true);
  });

  test("a version being read cannot be edited", async () => {
    const t = onRoadmap();
    t.reply("space.page.history", { versions: [version(9), version(8)], nextBefore: null });
    await t.controller.settled();
    t.select("version:8");
    t.controller.dispatch("space.activate", {});
    t.reply("space.page.version", {
      version: 8,
      at,
      title: "Roadmap",
      blocks: [block("b1", "p1", "Draft", "a")[2]],
    });
    await t.controller.settled();
    expect(t.view().view).toBe("version");
    const asked = t.calls.length;
    for (const action of ["space.edit", "space.delete", "space.tick", "space.move"]) {
      t.controller.dispatch(action, {});
    }
    t.controller.dispatch("space.activate", {});
    expect(t.calls).toHaveLength(asked);
  });

  test("the newest version is not restored over itself", async () => {
    const t = onRoadmap();
    t.reply("space.page.history", { versions: [version(9), version(8)], nextBefore: null });
    await t.controller.settled();
    t.select("version:9");
    t.controller.dispatch("space.restore", {});
    expect(t.statuses.at(-1)).toBe("This version is the page as it is.");
    expect(t.calls.some((call) => call.method === "space.page.restoreVersion")).toBe(false);
  });

  test("a comment whose block a restore took away is still shown", () => {
    const comment = {
      id: "c1",
      pageId: "p1",
      blockId: "gone",
      author: user,
      body: "Why?",
      resolvedAt: null,
      createdAt: at,
      updatedAt: at,
    };
    const t = inResearch([page("p1", "Roadmap"), ["comment", "c1", comment]]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    expect(t.texts("comment")[0]).toContain("Why? · on a block no longer on this page");
  });
});

describe("a chart on a page", () => {
  const chart = (labels: number, series: number) => ({
    type: "bar",
    title: "Signups",
    source: "Numbers from this page",
    request: "signups by month",
    labels: Array.from({ length: labels }, (_, index) => `m${index}`),
    series: Array.from({ length: series }, (_, index) => ({
      name: `s${index}`,
      values: Array.from({ length: labels }, () => 1),
    })),
  });
  const chartBlock = (id: string, labels = 2, series = 1) => {
    const [kind, key, fields] = block(id, "p1", "Signups (a chart; Numbers from this page)", "b");
    return [kind, key, { ...fields, kind: "chart", chart: chart(labels, series) }] as const;
  };
  const onPage = (...rows: ReadonlyArray<readonly [string, string, Record<string, unknown>]>) => {
    const t = inResearch([page("p1", "Status"), ...rows]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    return t;
  };

  test("draws its title, its numbers and where they came from", () => {
    const t = onPage(chartBlock("c1"));
    const rows = t.view().rows.filter((row) => row.blockKind === "chart");
    expect(rows.map((row) => row.key)).toEqual(Array(4).fill("block:c1"));
    expect(rows[0]!.text).toContain("Signups");
    expect(rows[1]!.text).toEndWith(" 1");
    expect(rows.at(-1)!.text.trim()).toBe("Numbers from this page");
    expect(rows.filter((row) => row.first)).toHaveLength(1);
  });

  test("shows its own words when the description cannot be read", () => {
    const [kind, key, fields] = chartBlock("c1");
    const t = onPage([kind, key, { ...fields, chart: "not a chart" }]);
    expect(t.texts("block")).toEqual(["Signups (a chart; Numbers from this page)"]);
  });

  test("shows its own words when its numbers do not match its labels", () => {
    const [kind, key, fields] = chartBlock("c1");
    const chart = { ...fields.chart, series: [{ name: "Signups", values: [3] }] };
    const t = onPage([kind, key, { ...fields, chart }]);
    expect(t.texts("block")).toEqual(["Signups (a chart; Numbers from this page)"]);
  });

  test("asks again from the words it was asked for in, and replaces itself", async () => {
    const t = onPage(chartBlock("c1"));
    t.select("block:c1");
    t.controller.dispatch("space.activate", {});
    const asked = t.asks.at(-1)!;
    expect(asked.value).toBe("signups by month");
    asked.onSubmit("signups by week");
    expect(t.statuses.at(-1)).toBe("Drawing a chart…");
    expect(t.calls.at(-1)).toEqual({
      method: "space.block.visualize",
      payload: { spaceId: "s1", pageId: "p1", request: "signups by week", blockId: "c1" },
    });
    t.reply("space.block.visualize", { block: chartBlock("c1")[2] });
    await t.controller.settled();
    expect(t.statuses.at(-1)).toBe("Drew “Signups”.");
  });

  test("a new chart goes after the selected block", () => {
    const t = onPage(block("b1", "p1", "Before", "a"));
    t.select("block:b1");
    t.controller.dispatch("space.visualize", {});
    expect(t.asks.at(-1)!.value).toBeUndefined();
    t.asks.at(-1)!.onSubmit("signups");
    expect(t.calls.at(-1)!.payload).toEqual({
      spaceId: "s1",
      pageId: "p1",
      request: "signups",
      afterBlockId: "b1",
    });
  });

  test("a chart from the add menu is a new one, even with a chart selected", () => {
    const t = onPage(chartBlock("c1"));
    t.select("block:c1");
    t.controller.dispatch("space.new", {});
    t.menus.at(-1)!.onChoose("chart");
    expect(t.asks.at(-1)!.value).toBeUndefined();
    t.asks.at(-1)!.onSubmit("signups");
    expect(t.calls.at(-1)!.payload).toEqual({
      spaceId: "s1",
      pageId: "p1",
      request: "signups",
      afterBlockId: "c1",
    });
  });

  test("off a page there is nothing to chart on", () => {
    const t = inResearch([page("p1", "Status")]);
    t.controller.dispatch("space.visualize", {});
    expect(t.asks).toEqual([]);
    expect(t.statuses.at(-1)).toBe("Open a page to ask for a chart.");
  });

  test("scrolls through itself when it is taller than the pane, then moves on", () => {
    const t = onPage(chartBlock("c1", 24, 4), block("b1", "p1", "After", "c"));
    t.select("block:c1");
    const top = () => t.view().rows[0]!.text;
    const before = top();
    t.controller.dispatch("space.next", {});
    expect(top()).not.toBe(before);
    expect(t.view().rows.some((row) => row.selected && row.key === "block:c1")).toBe(true);
    for (let step = 0; step < 100; step += 1) t.controller.dispatch("space.next", {});
    expect(t.view().rows.some((row) => row.selected && row.key === "block:b1")).toBe(true);
  });
});

describe("Markdown a page keeps as written", () => {
  const raw = (id: string, text: string) => {
    const [kind, key, fields] = block(id, "p1", text, "b");
    return [kind, key, { ...fields, kind: "raw" }] as const;
  };
  const onPage = (...rows: ReadonlyArray<readonly [string, string, Record<string, unknown>]>) => {
    const t = inResearch([page("p1", "Plan"), ...rows]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    return t;
  };
  /** The source as the rows show it, after the marker and the gutter. */
  const shown = (t: ReturnType<typeof onPage>) =>
    t
      .view()
      .rows.filter((row) => row.blockKind === "raw")
      .map((row) => row.text.slice(4));

  test("is a row per line, its spaces and blank lines kept and its tabs at stops of four", () => {
    const t = onPage(raw("r1", "  - nested\n\n```sh\n\tmake\na\tb\n```"));
    expect(shown(t)).toEqual(["  - nested", "", "```sh", "    make", "a   b", "```"]);
    expect(t.view().rows.filter((row) => row.blockKind === "raw" && row.first)).toHaveLength(1);
  });

  test("a line wider than the pane is cut short, never wrapped", () => {
    const t = onPage(raw("r1", `| ${"cell | ".repeat(20)}`));
    const rows = shown(t);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toEndWith("…");
  });

  test("is edited on one line, sent as typed with its spaces", () => {
    const t = onPage(raw("r1", "  | a |\n  | - |"));
    t.select("block:r1");
    t.controller.dispatch("space.edit", {});
    const field = t.asks.at(-1)!;
    expect(field).toMatchObject({ value: "  | a |\\n  | - |", untrimmed: true });
    const sent = () => t.calls.filter((call) => call.method === "space.block.update");
    field.onSubmit(field.value!);
    expect(sent()).toEqual([]);
    field.onSubmit(`${field.value}\\n  | b |`);
    expect(sent().at(-1)?.payload).toEqual({
      spaceId: "s1",
      blockId: "r1",
      text: "  | a |\n  | - |\n  | b |",
      // The words and revision the edit started from go with it, so a
      // concurrent edit merges instead of being overwritten.
      baseRevision: 0,
      baseText: "  | a |\n  | - |",
    });
  });
});

describe("a block written while it was being read", () => {
  const conflicted = (id: string, text: string, order: string) => {
    const [kind, key, fields] = block(id, "p1", text, order);
    return [
      kind,
      key,
      {
        ...fields,
        revision: 3,
        editSummary: "Recoloured the fox",
        conflict: {
          text: "The quick grey fox jumps",
          baseText: "The quick brown fox jumps",
          currentText: text,
          baseRevision: 2,
          currentRevision: 3,
          by: { type: "agent", threadId: "t1" },
          summary: "Recoloured the fox",
          origin: "agent",
          at,
        },
      },
    ] as const;
  };

  test("shows the summary and the unmerged words, and settles them from e", () => {
    const t = inResearch([page("p1", "Plan"), conflicted("b1", "The quick red fox jumps", "a")]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    const shown = t
      .view()
      .rows.filter((row) => row.kind === "block")
      .map((row) => row.text)
      .join("\n");
    expect(shown).toContain("Recoloured the fox");
    expect(shown).toContain("not merged");
    expect(shown).toContain("The quick grey fox jumps");

    t.select("block:b1");
    t.controller.dispatch("space.edit", {});
    const menu = t.menus.at(-1)!;
    menu.onChoose("take");
    expect(t.calls.find((call) => call.method === "space.block.resolveConflict")?.payload).toEqual({
      spaceId: "s1",
      blockId: "b1",
      text: "The quick grey fox jumps",
    });
  });

  test("an edit names the revision and words it was made from", () => {
    const t = inResearch([page("p1", "Plan"), conflicted("b1", "The quick red fox jumps", "a")]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.select("block:b1");
    t.controller.dispatch("space.edit", {});
    t.menus.at(-1)!.onChoose("edit");
    t.asks.at(-1)!.onSubmit("The quick red fox leaps");
    expect(t.calls.find((call) => call.method === "space.block.update")?.payload).toEqual({
      spaceId: "s1",
      blockId: "b1",
      text: "The quick red fox leaps",
      baseRevision: 3,
      baseText: "The quick red fox jumps",
    });
  });
});

describe("a heading", () => {
  const heading = (id: string, text: string, order: string, level?: number) => {
    const [kind, key, fields] = block(id, "p1", text, order);
    return [kind, key, { ...fields, kind: "heading", ...(level ? { level } : {}) }] as const;
  };

  test("carries its level's marks, a second level when it has none", () => {
    const t = inResearch([
      page("p1", "Plan"),
      heading("h1", "Top", "a", 1),
      heading("h2", "Steps", "b"),
      heading("h6", "Fine print", "c", 6),
    ]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    expect(t.texts("block")).toEqual(["# Top", "## Steps", "###### Fine print"]);
  });
});

describe("publishing a page as a site", () => {
  const publishPayload = (origin: string, action = "space.publish") => {
    const t = inResearch([page("p1", "Roadmap")], origin);
    t.select("page:p1");
    t.controller.dispatch(action, {});
    return t.calls.find((call) => call.method === "space.page.publish")?.payload;
  };

  test("a client that reached the MC on the LAN makes the link on that address", () => {
    expect(publishPayload("http://192.168.1.20:3773")).toEqual({
      spaceId: "s1",
      pageId: "p1",
      baseUrl: "http://192.168.1.20:3773",
    });
  });

  test("a client on loopback leaves the address to the MC", () => {
    expect(publishPayload("http://127.0.0.1:3773")).toEqual({ spaceId: "s1", pageId: "p1" });
  });

  test("over Tailscale the MC names the address, wherever the client reached it", () => {
    expect(publishPayload("http://192.168.1.20:3773", "space.publishTailscale")).toEqual({
      spaceId: "s1",
      pageId: "p1",
      tailscale: true,
    });
  });
});

describe("refusalText", () => {
  test("names text generation that is unavailable, wherever the client put the detail", () => {
    const error = Object.assign(new Error("No provider is set up."), {
      cause: { detail: { _tag: "SpaceTextGenerationError", reason: "unavailable" } },
    });
    expect(refusalText(error)).toBe(
      "Text generation is unavailable, so no page was made: No provider is set up.",
    );
  });

  test("passes the MC's own words through for any other refusal", () => {
    const error = Object.assign(new Error("A page cannot move inside itself."), {
      detail: { _tag: "SpaceError", reason: "cycle" },
    });
    expect(refusalText(error)).toBe("A page cannot move inside itself.");
  });
});

describe("a page's agent", () => {
  const agent = (fields: Record<string, unknown> = {}) =>
    [
      "pageAgent",
      "p1",
      {
        id: "p1",
        pageId: "p1",
        threadId: "t1",
        request: "tidy this",
        status: "running",
        edited: false,
        error: null,
        startedAt: at,
        endedAt: null,
        ...fields,
      },
    ] as const;

  const onRoadmap = (...rows: Array<readonly [string, string, Record<string, unknown>]>) =>
    watching({}, ...rows);
  const watching = (
    extra: Partial<SpaceControllerOptions>,
    ...rows: Array<readonly [string, string, Record<string, unknown>]>
  ) => {
    const t = inResearch([page("p1", "Roadmap"), ...rows], undefined, extra);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    return t;
  };

  test("it can open the thread it runs in, and says when that thread is gone", () => {
    const t = onRoadmap(agent());
    t.controller.dispatch("space.openAgentThread", {});
    expect(t.opened).toEqual(["t1"]);
    t.send("space:s1", events([11, "pageAgent", "p1", { s: { threadId: "gone" } }]));
    expect(t.view().message).toContain("o opens its thread");
    t.controller.dispatch("space.openAgentThread", {});
    expect(t.opened).toEqual(["t1"]);
    expect(t.statuses).toEqual(["The agent's thread is not available."]);
  });

  test("a question of its subagent is opened where it is answered, until it is", () => {
    let wait: ThreadWait | null = null;
    const t = watching({ threads: () => [{ id: "t1", title: "Work", wait }] }, agent());
    expect(t.view()).toMatchObject({ status: "ready" });
    wait = { kind: "secret", threadId: "t1-child" };
    t.controller.threadsChanged();
    expect(t.view().status).toBe("waiting");
    expect(t.view().message).toStartWith("The agent waits for a secret from you · o opens");
    t.controller.dispatch("space.pressMessage", {});
    expect(t.opened).toEqual(["t1-child"]);
    // An agent that has ended waits for nobody, whatever its thread does next.
    t.send("space:s1", events([11, "pageAgent", "p1", { s: { status: "completed" } }]));
    expect(t.view().status).toBe("ready");
    t.controller.dispatch("space.openAgentThread", {});
    expect(t.opened).toEqual(["t1-child", "t1"]);
  });

  test("a click on what a page without an agent says does nothing", () => {
    const t = onRoadmap();
    t.controller.dispatch("space.pressMessage", {});
    expect([t.opened, t.statuses]).toEqual([[], []]);
  });

  test("a second ask is not started while one is working", () => {
    const t = onRoadmap(agent());
    t.controller.dispatch("space.askAgent", {});
    expect(t.statuses).toEqual(["An agent is already working on this page: s stops it."]);
  });

  test("a page without an agent has nothing to stop", () => {
    const t = onRoadmap();
    t.controller.dispatch("space.stopAgent", {});
    expect(t.calls.some((call) => call.method === "space.page.stopAgent")).toBe(false);
    expect(t.statuses).toEqual(["No agent was asked on this page: A asks one."]);
  });

  test("an error that ends its own sentence is not given a second full stop", () => {
    const failed = onRoadmap(agent({ status: "failed", error: "The agent's turn failed." }));
    expect(failed.view().message).toStartWith(
      "The agent failed: The agent's turn failed. The page stays as it last wrote it.",
    );
    const stopped = onRoadmap(agent({ status: "stopped", error: "It was cut off.\n" }));
    expect(stopped.view().message).toStartWith("The agent stopped: It was cut off. ·");
  });

  test("a long request is clipped, and the rows make room for a wrapped message", () => {
    const blocks = Array.from({ length: 40 }, (_, index) =>
      block(`b${index}`, "p1", `Block ${index}`, `a${String(index).padStart(2, "0")}`),
    );
    const t = onRoadmap(...blocks, agent({ request: "tidy ".repeat(100) }));
    const said = t.view().message;
    expect(said.length).toBeLessThan(120);
    expect(said).toContain("…");
    const fitsOneLine = onRoadmap(...blocks).view().rows.length;
    expect(t.view().rows.length).toBeLessThan(fitsOneLine);
  });

  test("a page down under a wrapped message steps by the rows on show", () => {
    const blocks = Array.from({ length: 40 }, (_, index) =>
      block(`b${index}`, "p1", `Block ${index}`, `a${String(index).padStart(2, "0")}`),
    );
    const t = onRoadmap(...blocks, agent({ request: "tidy ".repeat(100) }));
    const selected = () =>
      t
        .view()
        .rows.find((row) => row.selected)!
        .text.slice(2)
        .trim();
    t.select("block:b0");
    const onShow = t.view().rows.length;
    t.controller.dispatch("space.pageDown", {});
    expect(selected()).toBe(`Block ${onShow}`);
  });

  test("an entry taller than the pane under a wrapped message scrolls a row at a time to its end", () => {
    const tall = `${Array.from({ length: 800 }, (_, index) => `w${index}`).join(" ")} end`;
    const t = onRoadmap(
      block("b0", "p1", tall, "a0"),
      block("b1", "p1", "After", "a1"),
      agent({ request: "tidy ".repeat(100) }),
    );
    t.select("block:b0");
    const shown = () => t.view().rows.map((row) => row.text);
    let before = shown();
    for (let step = 0; step < 200 && !before.some((text) => text.endsWith(" end")); step += 1) {
      t.controller.dispatch("space.next", {});
      const after = shown();
      expect(after[0]).toBe(before[1]);
      before = after;
    }
    expect(before.some((text) => text.endsWith(" end"))).toBe(true);
  });

  test("the palette offers the way out that fits what the agent is doing", () => {
    const titles = (t: ReturnType<typeof onRoadmap>) =>
      t.controller.commands().map((command) => command.action);
    const working = titles(onRoadmap(agent()));
    expect(working).toContain("space.stopAgent");
    expect(working).not.toContain("space.askAgent");
    const ended = titles(onRoadmap(agent({ status: "completed", endedAt: at })));
    expect(ended).toContain("space.dismissAgent");
    expect(ended).toContain("space.askAgent");
    expect(titles(onRoadmap())).not.toContain("space.openAgentThread");
  });
});

describe("a deck's agent", () => {
  const deck = (id: string, title: string) =>
    [
      "deck",
      id,
      { id, spaceId: "s1", title, trashedAt: null, createdAt: at, updatedAt: at },
    ] as const;
  const asked = (fields: Record<string, unknown> = {}) =>
    [
      "deckAgent",
      "d1",
      {
        id: "d1",
        deckId: "d1",
        threadId: "t1",
        request: "tidy this",
        status: "running",
        edited: false,
        error: null,
        startedAt: at,
        endedAt: null,
        ...fields,
      },
    ] as const;
  const onPitch = (...rows: Array<readonly [string, string, Record<string, unknown>]>) => {
    const t = inResearch([deck("d1", "Pitch"), deck("d2", "Other"), ...rows]);
    t.select("deck:d1");
    t.controller.dispatch("space.activate", {});
    return t;
  };
  const words = (text: string) => ({
    text,
    attachments: [],
    projectId: null,
    modelSelection: null,
    runtimeMode: "full-access" as const,
    interactionMode: "default" as const,
  });
  const sent = (t: ReturnType<typeof setup>, method: string) =>
    t.calls.filter((call) => call.method === method).map((call) => call.payload);

  test("its prompt asks with or without @agent, and a refusal comes back as words", async () => {
    const t = onPitch();
    const prompt = t.controller.prompt()!;
    expect(prompt).toMatchObject({ on: "deck", key: "deck:s1:d1", writes: "asks an agent" });
    for (const text of ["tidy this", "@agent tidy this"]) {
      const answer = prompt.submit(words(text));
      t.refuse("space.deck.askAgent", new Error("That model cannot run here."));
      expect(await answer).toBe("That model cannot run here.");
    }
    const ask = {
      spaceId: "s1",
      deckId: "d1",
      request: "tidy this",
      runtimeMode: "full-access",
      interactionMode: "default",
    };
    expect(sent(t, "space.deck.askAgent")).toEqual([ask, ask]);
  });

  test("a prompt left on one deck does not ask on the next", async () => {
    const t = onPitch();
    const prompt = t.controller.prompt()!;
    t.controller.dispatch("space.back", {});
    expect(t.controller.prompt()).toBeNull();
    t.select("deck:d2");
    t.controller.dispatch("space.activate", {});
    expect(await prompt.submit(words("tidy this"))).toBe("The deck is no longer open.");
    expect(sent(t, "space.deck.askAgent")).toEqual([]);
  });

  test("s stops its agent, and with none asked says how to ask one", () => {
    const t = onPitch(asked());
    t.controller.dispatch("space.newDeckOrStopAgent", {});
    expect(sent(t, "space.deck.stopAgent")).toEqual([
      { spaceId: "s1", deckId: "d1", threadId: "t1" },
    ]);
    t.controller.dispatch("space.pressMessage", {});
    expect(t.opened).toEqual(["t1"]);
    t.controller.dispatch("space.open", {});
    t.send("space:s1", events([11, "deckAgent", "d1", { d: true }]));
    t.controller.dispatch("space.newDeckOrStopAgent", {});
    expect(sent(t, "space.deck.stopAgent")).toHaveLength(1);
    expect(t.statuses).toEqual(["No agent was asked on this deck: A asks one."]);
  });

  test("a stop or a dismissal means the ask that was shown, not the one after it", async () => {
    const [stopped, dismissed] = ["space.deck.stopAgent", "space.deck.dismissAgent"];
    const over = "That agent's work was already over. Nothing was changed.";
    for (const [method, status] of [
      [stopped, "running"],
      [dismissed, "completed"],
    ] as const) {
      const t = onPitch(asked({ status }));
      const { action } = t.controller
        .commands()
        .find((command) => ["space.stopAgent", "space.dismissAgent"].includes(command.action))!;
      const { payload } = t.controller.commands().find((command) => command.action === action)!;
      // The palette stays open while that ask ends and another is made.
      t.send("space:s1", events([11, "deckAgent", "d1", { d: true }]));
      t.send("space:s1", events([12, "deckAgent", "d1", { s: asked({ threadId: "t2" })[2] }]));
      t.controller.dispatch(action, payload);
      expect(sent(t, method)).toEqual([{ spaceId: "s1", deckId: "d1", threadId: "t1" }]);
      t.refuse(method, new Error(over));
      await t.controller.settled();
      expect(t.statuses.at(-1)).toBe(over);
      expect(t.view().message).toContain("An agent is working on");
      // The key means the one in view, which is the next ask by now.
      if (method === stopped) {
        t.controller.dispatch("space.stopAgent", {});
        expect(sent(t, method).at(-1)).toMatchObject({ threadId: "t2" });
      }
    }
  });

  test("another deck says nothing about it", () => {
    const t = inResearch([deck("d1", "Pitch"), deck("d2", "Other"), asked()]);
    t.select("deck:d2");
    t.controller.dispatch("space.activate", {});
    expect(t.view().message).not.toContain("agent is working");
    t.controller.dispatch("space.stopAgent", {});
    expect(sent(t, "space.deck.stopAgent")).toEqual([]);
    expect(t.statuses).toEqual(["No agent was asked on this deck: A asks one."]);
  });
});

describe("a page's prompt", () => {
  const onRoadmap = () => {
    const t = inResearch([page("p1", "Roadmap")]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    return t;
  };
  const words = (text: string, attachments: ReadonlyArray<never> = []) => ({
    text,
    attachments,
    projectId: "p1",
    modelSelection: null,
    runtimeMode: "full-access" as const,
    interactionMode: "default" as const,
  });
  const sent = (t: ReturnType<typeof setup>, method: string) =>
    t.calls.filter((call) => call.method === method).map((call) => call.payload);

  test("aims at the open page, and ^P moves the keys to it and back", async () => {
    const t = onRoadmap();
    await t.controller.settled();
    expect(t.controller.prompt()).toMatchObject({
      key: "page:s1:p1",
      title: "Roadmap",
      writes: "writes a paragraph",
      defaultProjectId: "p1",
    });
    expect(t.controller.mode()).toBe("space");
    t.controller.dispatch("space.prompt", {});
    expect(t.controller.mode()).toBe("pagePrompt");
    t.controller.dispatch("space.focus", {});
    expect(t.controller.mode()).toBe("space");
    t.controller.dispatch("space.back", {});
    expect(t.controller.prompt()).toBeNull();
  });

  test("plain words write a block of the kind / chose, and a heading is one block", async () => {
    const t = onRoadmap();
    const prompt = t.controller.prompt()!;
    expect(prompt.kinds.map((kind) => kind.label)).toContain("Visualize");
    expect(prompt.kinds.map((kind) => kind.label)).not.toContain("Chart");
    expect(prompt.chooseKind("heading")).toBe("");
    expect(t.controller.prompt()!.writes).toBe("writes a heading");
    const written = t.controller.prompt()!.submit(words("Plans"));
    t.reply("space.block.insert", { block: block("b1", "p1", "Plans", "a0")[2] });
    expect(await written).toBeNull();
    expect(sent(t, "space.block.insert")).toEqual([
      { spaceId: "s1", pageId: "p1", kind: "heading", text: "Plans" },
    ]);
    expect(t.controller.prompt()!.writes).toBe("writes a paragraph");
    expect(prompt.chooseKind("chart")).toBe("/visualize ");
  });

  test("@agent asks with the prompt's choices, and a refusal comes back as words", async () => {
    const t = onRoadmap();
    const asked = t.controller.prompt()!.submit(words("@agent tidy this"));
    t.refuse("space.page.askAgent", new Error("That model cannot run here."));
    expect(await asked).toBe("That model cannot run here.");
    expect(sent(t, "space.page.askAgent")).toEqual([
      {
        spaceId: "s1",
        pageId: "p1",
        request: "tidy this",
        projectId: "p1",
        runtimeMode: "full-access",
        interactionMode: "default",
      },
    ]);
  });

  test("files and mentions of threads go only with an ask", async () => {
    const t = onRoadmap();
    const upload = { type: "image", name: "a.png" } as never;
    const { submit } = t.controller.prompt()!;
    const refused = "Files and threads go with an ask: start the prompt with @agent.";
    expect(await submit(words("Plans", [upload]))).toBe(refused);
    expect(await submit({ ...words("Plans"), mentions: true })).toBe(refused);
    expect(sent(t, "space.block.insert")).toEqual([]);
    const context = { version: 1, records: [{ kind: "thread", threadId: "t1" }] } as never;
    void submit({ ...words("@agent tidy this", [upload]), context, mentions: true });
    expect(sent(t, "space.page.askAgent")).toMatchObject([{ attachments: [upload], context }]);
  });

  test("/visualize lets go of the prompt while the chart is drawn, and says why one was not", async () => {
    const t = onRoadmap();
    // The prompt is free before the MC answers: a model draws the chart.
    expect(await t.controller.prompt()!.submit(words("/visualize sales by month"))).toBeNull();
    expect(sent(t, "space.block.visualize")).toEqual([
      { spaceId: "s1", pageId: "p1", request: "sales by month" },
    ]);
    expect(t.statuses.at(-1)).toBe("Drawing a chart…");
    t.refuse("space.block.visualize", new Error("No numbers to chart."));
    await t.controller.settled();
    expect(t.statuses.at(-1)).toBe("No numbers to chart.");
  });
});

describe("images", () => {
  const image = (id: string, name: string, trashedAt: string | null = null) =>
    ["image", id, { id, spaceId: "s1", name, prompt: null, trashedAt }] as const;
  const placed = (id: string, imageId: string, text: string) =>
    ["block", id, { ...block(id, "p1", text, id)[2], kind: "image", imageId }] as const;
  const onPage = (rows: Parameters<typeof inResearch>[0]) => {
    const t = inResearch([page("p1", "Roadmap"), ...rows]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    return t;
  };

  test("a page puts what a terminal cannot draw in words, caption and all", () => {
    const t = onPage([
      image("i1", "cat.png"),
      image("i2", "dog.png", "2026-07-15T12:00:00.000Z"),
      placed("a", "i1", "cat.png"),
      placed("b", "i1", "the family cat"),
      placed("c", "i2", "dog.png"),
      placed("d", "gone", "fox.png"),
    ]);
    expect(t.texts("block")).toEqual([
      "[image: cat.png]",
      "[image: cat.png] the family cat",
      "[image: dog.png is in the trash]",
      "[image: fox.png was deleted]",
    ]);
  });

  test("an image by its address is its caption and where it is, never fetched", () => {
    const byAddress = (id: string, text: string) =>
      [
        "block",
        id,
        { ...block(id, "p1", text, id)[2], kind: "image", url: "https://x.test/a.png" },
      ] as const;
    const t = onPage([byAddress("a", "A cat"), byAddress("b", "")]);
    expect(t.texts("block")).toEqual([
      "[image: A cat] https://x.test/a.png",
      "[image] https://x.test/a.png",
    ]);
  });

  test("Esc from the images goes back to where they were opened", () => {
    const t = onPage([]);
    t.controller.dispatch("space.images", {});
    expect(t.view().view).toBe("images");
    t.controller.dispatch("space.back", {});
    expect(t.view().view).toBe("page");
  });

  test("an upload that fails says so and adds nothing", async () => {
    const t = inResearch([]);
    t.controller.dispatch("space.images", {});
    t.controller.dispatch("space.import", {});
    t.uploads.fails = true;
    t.asks.at(-1)!.onSubmit("/home/me/cat.png");
    await Bun.sleep(0);
    t.reply("attachments.createUploadUrl", { attachmentId: "a1", relativeUrl: "/up/a1" });
    await t.controller.settled();
    expect(t.statuses.at(-1)).toBe("The MC refused the upload (413).");
    expect(t.calls.map((call) => call.method)).not.toContain("space.image.add");
  });

  test("the content of a file decides its type, not its name", () => {
    const ascii = (text: string) => new TextEncoder().encode(text);
    expect(imageTypeOf(PNG)).toBe("image/png");
    expect(imageTypeOf(Uint8Array.from([0xff, 0xd8, 0xff, 0xe0]))).toBe("image/jpeg");
    expect(imageTypeOf(ascii("GIF89a"))).toBe("image/gif");
    expect(imageTypeOf(ascii("RIFF\0\0\0\0WEBPVP8 "))).toBe("image/webp");
    expect(imageTypeOf(ascii("<svg xmlns='http://www.w3.org/2000/svg'/>"))).toBeNull();
    expect(imageTypeOf(ascii("only words"))).toBeNull();
  });

  test("names image generation that failed", () => {
    const error = Object.assign(new Error("No file."), {
      detail: { _tag: "SpaceImageGenerationError", reason: "failed" },
    });
    expect(refusalText(error)).toBe("Image generation failed, so no image was made: No file.");
  });
});

describe("project files", () => {
  test("a file opens as a page of its project's Space, with no Space of the user's", async () => {
    const t = setup();
    t.controller.dispatch("space.openProjectFile", { projectId: "p1", path: "docs/guide.md" });
    t.reply("space.page.openFile", { spaceId: "ps1", page: page("g1", "Guide")[2], created: true });
    await t.controller.settled();
    // The pane it shows asks for its Spaces afterwards; nothing is asked before the file.
    expect(t.calls[0]).toEqual({
      method: "space.page.openFile",
      payload: { projectId: "p1", relativePath: "docs/guide.md" },
    });
    expect(t.statuses.at(-1)).toBe("Opened docs/guide.md as the page “Guide”.");
  });

  test("the project's Space stays open once the Spaces arrive without it", async () => {
    const t = setup();
    t.controller.dispatch("space.openProjectFile", { projectId: "p1", path: "docs/guide.md" });
    t.reply("space.page.openFile", { spaceId: "ps1", page: page("g1", "Guide")[2], created: true });
    await t.controller.settled();
    const shop = { id: "ps1", projectId: "p1", name: "shop", createdAt: at, updatedAt: at };
    t.send("spaces", snapshot(1, [space("s1", "Research"), ["projectSpace", "ps1", shop]]));
    t.send("space:ps1", snapshot(10, [page("g1", "Guide")]));
    expect(t.statuses).not.toContain("The Space was deleted.");
    expect(t.view().title).toBe("page · Guide");
    t.controller.dispatch("space.back", {});
    expect(t.view().title).toBe("space · shop");
  });

  test("a file opened again is the page it already is", async () => {
    const t = setup();
    t.controller.dispatch("space.openProjectFile", { projectId: "p1", path: "docs/guide.md" });
    t.reply("space.page.openFile", {
      spaceId: "ps1",
      page: page("g1", "Guide")[2],
      created: false,
    });
    await t.controller.settled();
    expect(t.statuses.at(-1)).toBe("docs/guide.md is the page “Guide”.");
  });

  test("a project no machine lists is not asked of this MC", async () => {
    const t = setup();
    t.controller.dispatch("space.openProjectFile", { projectId: "env2:p9", paths: ["a.md"] });
    await t.controller.settled();
    expect(t.statuses.at(-1)).toStartWith("That project is on no machine");
    expect(t.calls).toEqual([]);
  });

  test("a list the MC failed to give is asked for again", async () => {
    const t = setup();
    t.projectFiles.byHand = true;
    expect(t.controller.spaceFileKind("p1", "docs/guide.md")).toBeNull();
    t.refuse("space.files.list", new Error("lost the connection"));
    await t.controller.settled();
    expect(t.controller.spaceFileKind("p1", "docs/guide.md")).toBeNull();
    t.reply("space.files.list", {
      config: "default",
      files: [{ relativePath: "docs/guide.md", kind: "page", page: null }],
    });
    await t.controller.settled();
    expect(t.controller.spaceFileKind("p1", "docs/guide.md")).toBe("page");
    expect(t.calls.filter((call) => call.method === "space.files.list")).toHaveLength(2);
  });
});

describe("projects in the Space's pages", () => {
  const guide = page("g1", "Guide", {
    spaceId: "ps1",
    file: { projectId: "p1", path: "docs/guide.md", missing: false, conflictAt: null },
  });
  const shop = { id: "ps1", projectId: "p1", name: "shop", createdAt: at, updatedAt: at };

  /** In Research, with shop's Space files listed. */
  async function withShop(paths: string[], sections = memoryMutedThreads()) {
    const t = inResearch([page("p1", "Plan")], undefined, { projectSections: sections });
    t.projectFiles.paths = paths;
    t.controller.dispatch("space.close", {});
    t.controller.dispatch("space.open", {});
    await t.controller.settled();
    t.send("spaces", snapshot(2, [space("s1", "Research"), ["projectSpace", "ps1", shop]]));
    t.select("space:s1");
    t.controller.dispatch("space.activate", {});
    t.send("space:s1", snapshot(10, [page("p1", "Plan")]), -1);
    return t;
  }

  test("a project shows after the Space's pages, collapsed, and expands to its files by folder", async () => {
    const t = await withShop(["docs/guide.md", "README.md"]);
    expect(t.view().rows.map((row) => row.key)).toEqual(["page:p1", "project:p1"]);
    expect(t.texts("project")).toEqual(["▸ shop"]);
    t.select("project:p1");
    t.controller.dispatch("space.activate", {});
    const drawn = () =>
      t
        .view()
        .rows.slice(1)
        .map((row) => row.text.trim());
    // A folder starts collapsed too.
    expect(drawn()).toEqual(["▸ ▾ shop", "▸ docs/", "README.md"]);
    t.select("folder:p1|docs");
    t.controller.dispatch("space.activate", {});
    expect(drawn()).toEqual(["▾ shop", "▸ ▾ docs/", "guide.md", "README.md"]);
    t.controller.dispatch("space.activate", {});
    expect(t.texts("file")).toEqual(["README.md"]);
    t.select("project:p1");
    t.controller.dispatch("space.activate", {});
    expect(t.texts("file")).toEqual([]);
  });

  test("an archived project is not offered to scan or to edit a file of", async () => {
    const shop = { id: "p1", title: "shop" };
    const docs = { id: "p2", title: "docs" };
    const old = { id: "p3", title: "old", archived: true };
    let projects = [shop, docs, old];
    const t = setup(undefined, { projects: () => projects });
    for (const action of ["space.scanFiles", "space.openProjectFile"]) {
      t.controller.dispatch(action, {});
      expect(t.menus.at(-1)!.options.map((option) => option.label)).toEqual(["shop", "docs"]);
    }
    expect(t.menus).toHaveLength(2);
    // One left is taken without asking.
    projects = [shop, old];
    t.controller.dispatch("space.scanFiles", {});
    expect(t.menus).toHaveLength(2);
    expect(t.calls.at(-1)).toEqual({ method: "space.files.scan", payload: { projectId: "p1" } });
  });

  test("a project with no Space files has no section", async () => {
    const t = await withShop([]);
    expect(t.texts("project")).toEqual([]);
  });

  test("the expanded sections are remembered for the next start", async () => {
    const sections = memoryMutedThreads();
    // A project removed since is forgotten with the next change, its folders with it.
    sections.save(["gone", "gone|docs"]);
    const t = await withShop(["docs/guide.md"], sections);
    t.select("project:p1");
    t.controller.dispatch("space.activate", {});
    expect(sections.load()).toEqual(["p1"]);
    t.select("folder:p1|docs");
    t.controller.dispatch("space.activate", {});
    expect(sections.load()).toEqual(["p1", "p1|docs"]);
    const again = await withShop(["docs/guide.md"], sections);
    expect(again.texts("project")).toEqual(["▾ shop"]);
    expect(again.texts("file")).toEqual(["guide.md"]);
  });

  test("a remembered folder the project's files are no longer in is forgotten", async () => {
    const sections = memoryMutedThreads();
    sections.save(["p1", "p1|docs", "p1|notes", "p1|docs/api"]);
    const t = await withShop(["docs/guide.md", "README.md"], sections);
    expect(sections.load()).toEqual(["p1", "p1|docs"]);
    expect(t.texts("file")).toEqual(["guide.md", "README.md"]);
  });

  test("a file picked in its section opens from the project's Space, and back is the Space it was picked in", async () => {
    const t = await withShop(["docs/guide.md"]);
    t.select("project:p1");
    t.controller.dispatch("space.activate", {});
    t.select("folder:p1|docs");
    t.controller.dispatch("space.activate", {});
    t.select("file:p1|docs/guide.md");
    t.controller.dispatch("space.activate", {});
    t.reply("space.page.openFile", { spaceId: "ps1", page: guide[2], created: false });
    await t.controller.settled();
    t.send("space:ps1", snapshot(10, [guide]));
    expect(t.view().title).toBe("page · Guide");
    t.controller.dispatch("space.back", {});
    expect(t.view().title).toBe("space · Research");
    expect(t.view().rows.find((row) => row.selected)?.key).toBe("file:p1|docs/guide.md");
  });

  test("back from a page whose file went, or came back, while it was open is on the row it has now", async () => {
    const t = await withShop(["docs/guide.md", "README.md"]);
    t.projectFiles.byHand = true;
    const listed = async (paths: string[], missing: string[]) => {
      const entry = (relativePath: string) => ({
        relativePath,
        kind: "page",
        page: { spaceId: "ps1", pageId: "g1", title: "Guide" },
      });
      t.reply("space.files.list", {
        config: "default",
        files: paths.map(entry),
        missing: missing.map(entry),
        spaceId: "ps1",
      });
      // Not `settled`: the page's own reading of its file stays unanswered here.
      await new Promise((resolve) => setTimeout(resolve, 0));
    };
    const selected = () => t.view().rows.find((row) => row.selected)?.key;
    const wentAway = {
      file: { projectId: "p1", path: "docs/guide.md", missing: true, conflictAt: null },
    };
    const asked = () => t.calls.filter((call) => call.method === "space.files.list").length;
    t.select("project:p1");
    t.controller.dispatch("space.activate", {});
    t.select("folder:p1|docs");
    t.controller.dispatch("space.activate", {});
    t.select("file:p1|docs/guide.md");
    t.controller.dispatch("space.activate", {});
    t.reply("space.page.openFile", { spaceId: "ps1", page: guide[2], created: false });
    await t.controller.settled();
    t.send("space:ps1", snapshot(10, [guide]));
    t.send("space:ps1", events([11, "page", "g1", { s: wentAway }]));
    t.controller.dispatch("space.back", {});
    await listed(["README.md"], ["docs/guide.md"]);
    expect(selected()).toBe("gone:p1|g1");

    t.controller.dispatch("space.activate", {});
    t.send("space:ps1", snapshot(11, [["page", "g1", { ...guide[2], ...wentAway }]]));
    const before = asked();
    t.controller.dispatch("space.back", {});
    // The list says so already: nothing is asked.
    expect(asked()).toBe(before);
    expect(selected()).toBe("gone:p1|g1");

    t.controller.dispatch("space.activate", {});
    t.send("space:ps1", snapshot(12, [guide]));
    t.controller.dispatch("space.back", {});
    // Moved off meanwhile, the selection stays where the user put it.
    t.select("file:p1|README.md");
    await listed(["docs/guide.md", "README.md"], []);
    expect(selected()).toBe("file:p1|README.md");
  });

  test("a page made of a selected file asks where only while the user is still there", async () => {
    const t = await withShop(["README.md"]);
    t.select("project:p1");
    t.controller.dispatch("space.activate", {});
    const copy = () => {
      t.select("file:p1|README.md");
      t.controller.dispatch("space.copyPage", {});
    };
    const answer = async () => {
      t.reply("space.page.openFile", { spaceId: "ps1", page: guide[2], created: false });
      await t.controller.settled();
    };
    copy();
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    await answer();
    expect(t.menus).toHaveLength(0);
    t.controller.dispatch("space.back", {});
    copy();
    t.controller.dispatch("space.images", {});
    expect(t.view().view).toBe("images");
    await answer();
    expect(t.menus).toHaveLength(0);
    t.controller.dispatch("space.back", {});
    copy();
    await answer();
    expect(t.menus.map((menu) => menu.title)).toEqual(["Make an ordinary page of “Guide” in"]);
  });

  test("a file opened from elsewhere expands its section and folders, and its page goes back to a Space of the user's", async () => {
    const sections = memoryMutedThreads();
    const t = setup(undefined, { projectSections: sections });
    t.projectFiles.paths = ["docs/guide.md"];
    t.controller.dispatch("space.openProjectFile", { projectId: "p1", path: "docs/guide.md" });
    t.reply("space.page.openFile", { spaceId: "ps1", page: guide[2], created: true });
    await t.controller.settled();
    t.send("spaces", snapshot(1, [space("s1", "Research"), ["projectSpace", "ps1", shop]]));
    t.send("space:ps1", snapshot(10, [guide]));
    expect(sections.load()).toEqual(["p1", "p1|docs"]);
    t.controller.dispatch("space.back", {});
    expect(t.view().title).toBe("space · Research");
    expect(t.view().rows.find((row) => row.selected)?.key).toBe("file:p1|docs/guide.md");
  });

  test("a file's page deleted for good goes back to the user's Space, not the project's", async () => {
    const t = await withShop(["docs/guide.md"]);
    t.controller.dispatch("space.openProjectFile", { projectId: "p1", path: "docs/guide.md" });
    t.reply("space.page.openFile", { spaceId: "ps1", page: guide[2], created: false });
    await t.controller.settled();
    t.send("space:ps1", snapshot(10, [guide]));
    t.send("space:ps1", snapshot(11, []));
    expect(t.view().title).toBe("space · Research");
  });
});

describe("Space search and links", () => {
  test("searches pages via space.search and opens the selected hit", async () => {
    const t = inResearch([page("p1", "Roadmap"), page("p2", "Architecture")]);
    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("architecture");
    expect(t.view().view).toBe("search");
    expect(t.view().title).toBe("search · Research · architecture");
    expect(t.calls.at(-1)).toEqual(
      expect.objectContaining({
        method: "space.search",
        payload: expect.objectContaining({ spaceId: "s1", query: "architecture" }),
      }),
    );
    t.reply("space.search", {
      results: [
        {
          pageId: "p2",
          title: "Architecture",
          snippet: "System architecture overview",
          matchedIn: "title",
          blockId: null,
        },
      ],
    });
    await t.controller.settled();
    expect(t.texts("searchHit")).toEqual(["Architecture — System architecture overview"]);
    t.select("searchHit:p2");
    t.controller.dispatch("space.activate", {});
    expect(t.view().view).toBe("page");
    expect(t.view().title).toBe("page · Architecture");
  });

  test("shows outgoing links, backlinks, and dead links and navigates on Enter", async () => {
    const t = inResearch([page("p1", "Roadmap"), page("p2", "Architecture")]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.controller.dispatch("space.links", {});
    expect(t.view().view).toBe("links");
    expect(t.view().title).toBe("links · Roadmap");
    t.reply("space.page.links", {
      outgoing: [
        {
          blockId: "b1",
          kind: "wikilink",
          raw: "[[Architecture]]",
          label: "Architecture",
          targetPageId: "p2",
          targetTitle: "Architecture",
          dead: false,
          reason: null,
        },
      ],
      backlinks: [
        {
          sourcePageId: "p2",
          sourceTitle: "Architecture",
          blockId: "b2",
          kind: "wikilink",
          label: "Roadmap",
          snippet: "See [[Roadmap]]",
        },
      ],
    });
    t.reply("space.links.dead", {
      deadLinks: [
        {
          sourcePageId: "p1",
          sourceTitle: "Roadmap",
          blockId: "b3",
          kind: "wikilink",
          raw: "[[Missing]]",
          label: "Missing",
          targetPageId: null,
          targetTitle: "Missing",
          reason: "missing",
        },
      ],
    });
    await t.controller.settled();
    expect(t.texts("link")).toEqual(["Architecture"]);
    expect(t.texts("backlink")).toEqual(["Architecture — See [[Roadmap]]"]);
    expect(t.texts("deadLink")).toEqual(["Roadmap → Missing (missing)"]);
    t.select("link:0");
    t.controller.dispatch("space.activate", {});
    expect(t.view().view).toBe("page");
    expect(t.view().title).toBe("page · Architecture");
  });

  const outgoing = (blockId: string, targetPageId: string, targetTitle: string) => ({
    blockId,
    kind: "wikilink",
    raw: `[[${targetTitle}]]`,
    label: targetTitle,
    targetPageId,
    targetTitle,
    dead: false,
    reason: null,
  });

  /** Roadmap's links view, answered with `links` going out. */
  const roadmapLinks = async (links: ReadonlyArray<ReturnType<typeof outgoing>>) => {
    const t = inResearch([page("p1", "Roadmap"), page("p2", "Architecture")]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.controller.dispatch("space.links", {});
    t.reply("space.page.links", { outgoing: links, backlinks: [] });
    t.reply("space.links.dead", { deadLinks: [] });
    await t.controller.settled();
    return t;
  };

  test("two links to one page are two rows, each selectable", async () => {
    const t = await roadmapLinks([
      outgoing("b1", "p2", "Architecture"),
      outgoing("b2", "p2", "Architecture"),
    ]);
    const keys = t
      .view()
      .rows.filter((row) => row.kind === "link" && row.first)
      .map((row) => row.key);
    expect(keys).toEqual(["link:0", "link:1"]);
    t.select("link:1");
    const marked = t
      .view()
      .rows.filter((row) => row.kind === "link" && row.text.startsWith("▸"))
      .map((row) => row.key);
    expect(marked).toEqual(["link:1"]);
    t.controller.dispatch("space.activate", {});
    expect(t.view().title).toBe("page · Architecture");
  });

  test("refreshing the links view asks again about the page it shows", async () => {
    const t = await roadmapLinks([outgoing("b1", "p2", "Architecture")]);
    t.controller.dispatch("space.links", {});
    expect(t.view().view).toBe("links");
    expect(t.view().title).toBe("links · Roadmap");
    expect(t.calls.filter((call) => call.method === "space.page.links").at(-1)!.payload).toEqual(
      expect.objectContaining({ pageId: "p1" }),
    );
    expect(t.statuses).not.toContain("Open or select a page to see its links.");
  });

  test("editing keys do nothing in the search and links views", async () => {
    const t = await roadmapLinks([outgoing("b1", "p2", "Architecture")]);
    const before = t.calls.length;
    const asked = t.asks.length;
    for (const action of ["space.delete", "space.new", "space.edit", "space.move", "space.tick"]) {
      expect(t.controller.dispatch(action, {})).toBe(true);
    }
    expect(t.calls.length).toBe(before);
    expect(t.asks.length).toBe(asked);
    expect(t.view().view).toBe("links");
    const actions = t.controller.commands().map((command) => command.action);
    expect(actions).toContain("space.links");
    expect(actions).toContain("space.search");
    expect(actions).not.toContain("space.new");
    expect(actions).not.toContain("space.delete");

    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("road");
    expect(t.view().view).toBe("search");
    const searching = t.calls.length;
    for (const action of ["space.delete", "space.new", "space.edit"]) {
      t.controller.dispatch(action, {});
    }
    expect(t.calls.length).toBe(searching);
    expect(t.controller.commands().map((command) => command.action)).not.toContain("space.edit");
  });

  test("a link to a page under a trashed parent never opens as live", async () => {
    const t = inResearch([
      page("p1", "Hub"),
      page("parent", "Archive", { trashedAt: at }),
      page("child", "Spec", { parentPageId: "parent" }),
    ]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.controller.dispatch("space.links", {});
    // Even if the link list is stale and still shows `child` as live, opening it refuses.
    t.reply("space.page.links", {
      outgoing: [outgoing("b1", "child", "Spec")],
      backlinks: [
        {
          sourcePageId: "child",
          sourceTitle: "Spec",
          blockId: "b2",
          kind: "wikilink",
          label: "Hub",
          snippet: "See [[Hub]]",
        },
      ],
    });
    t.reply("space.links.dead", { deadLinks: [] });
    await t.controller.settled();

    t.select("link:0");
    t.controller.dispatch("space.activate", {});
    expect(t.view().view).toBe("links");
    expect(t.statuses.at(-1)).toContain("in the trash");

    t.select("backlink:child|0");
    t.controller.dispatch("space.activate", {});
    expect(t.view().view).toBe("links");
    expect(t.statuses.at(-1)).toContain("in the trash");
  });

  test("the open links view refreshes live on Space stream changes and keeps selection", async () => {
    const t = inResearch(
      [page("p1", "Roadmap"), page("p2", "Architecture"), page("p3", "Ops")],
      undefined,
      { linksRefreshMs: 20 },
    );
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.controller.dispatch("space.links", {});
    t.reply("space.page.links", {
      outgoing: [outgoing("b1", "p2", "Architecture"), outgoing("b2", "p3", "Ops")],
      backlinks: [],
    });
    t.reply("space.links.dead", { deadLinks: [] });
    await t.controller.settled();

    t.select("link:1");
    // Two quick stream edits coalesce into one refresh after the debounce window.
    t.send(
      "space:s1",
      events([11, "block", "b3", { s: block("b3", "p2", "See [[Roadmap]]", "a")[2] }]),
    );
    t.send(
      "space:s1",
      events([12, "block", "b4", { s: block("b4", "p3", "See [[Missing]]", "a")[2] }]),
    );
    expect(t.calls.filter((call) => call.method === "space.page.links")).toHaveLength(1);
    await Bun.sleep(45);
    expect(t.calls.filter((call) => call.method === "space.page.links")).toHaveLength(2);
    expect(t.calls.filter((call) => call.method === "space.links.dead")).toHaveLength(2);
    // Existing rows stay visible while refreshing in place.
    expect(t.texts("link")).toEqual(["Architecture", "Ops"]);

    // Another stream change while the refresh is in flight queues one follow-up refresh.
    t.send("space:s1", events([13, "block", "b5", { s: block("b5", "p3", "More text", "b")[2] }]));
    t.reply("space.page.links", {
      outgoing: [outgoing("b1", "p2", "Architecture"), outgoing("b2", "p3", "Ops")],
      backlinks: [
        {
          sourcePageId: "p2",
          sourceTitle: "Architecture",
          blockId: "b3",
          kind: "wikilink",
          label: "Roadmap",
          snippet: "See [[Roadmap]]",
        },
      ],
    });
    t.reply("space.links.dead", {
      deadLinks: [
        {
          sourcePageId: "p3",
          sourceTitle: "Ops",
          blockId: "b4",
          kind: "wikilink",
          raw: "[[Missing]]",
          label: "Missing",
          targetPageId: null,
          targetTitle: "Missing",
          reason: "missing",
        },
      ],
    });
    await Bun.sleep(0);
    expect(t.calls.filter((call) => call.method === "space.page.links")).toHaveLength(3);
    t.reply("space.page.links", {
      outgoing: [outgoing("b1", "p2", "Architecture"), outgoing("b2", "p3", "Ops")],
      backlinks: [
        {
          sourcePageId: "p2",
          sourceTitle: "Architecture",
          blockId: "b3",
          kind: "wikilink",
          label: "Roadmap",
          snippet: "See [[Roadmap]]",
        },
      ],
    });
    t.reply("space.links.dead", {
      deadLinks: [
        {
          sourcePageId: "p3",
          sourceTitle: "Ops",
          blockId: "b4",
          kind: "wikilink",
          raw: "[[Missing]]",
          label: "Missing",
          targetPageId: null,
          targetTitle: "Missing",
          reason: "missing",
        },
      ],
    });
    await t.controller.settled();

    expect(t.texts("backlink")).toEqual(["Architecture — See [[Roadmap]]"]);
    expect(t.texts("deadLink")).toEqual(["Ops → Missing (missing)"]);
    // Selection stayed on the second outgoing link across the live refresh.
    const marked = t
      .view()
      .rows.filter((row) => row.kind === "link" && row.text.startsWith("▸"))
      .map((row) => row.key);
    expect(marked).toEqual(["link:1"]);
    t.controller.dispose();
  });

  test("leaving the links view cancels a pending live refresh and drops late replies", async () => {
    const t = inResearch([page("p1", "Roadmap")], undefined, { linksRefreshMs: 20 });
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.controller.dispatch("space.links", {});
    t.reply("space.page.links", { outgoing: [], backlinks: [] });
    t.reply("space.links.dead", { deadLinks: [] });
    await t.controller.settled();

    t.send("space:s1", events([11, "block", "b1", { s: block("b1", "p1", "Hi", "a")[2] }]));
    t.controller.dispatch("space.back", {});
    expect(t.view().view).toBe("page");
    await Bun.sleep(45);
    expect(t.calls.filter((call) => call.method === "space.page.links")).toHaveLength(1);
    t.controller.dispose();
  });

  test("deleting the shown page for good leaves the links view for the pages tree", async () => {
    const t = await roadmapLinks([]);
    t.send("space:s1", events([11, "page", "p1", { d: true }]));
    expect(t.view().view).toBe("pages");
    t.controller.dispose();
  });
});

describe("Space search hit scroll and highlight", () => {
  const manyBlocks = (pageId: string, count: number) =>
    Array.from({ length: count }, (_, i) =>
      block(
        `b${i + 1}`,
        pageId,
        `Paragraph ${String(i + 1).padStart(2, "0")}`,
        `a${String(i + 1).padStart(3, "0")}`,
      ),
    );

  test("opening a search hit scrolls to its block, marks it, and keeps the mark until the selection moves", async () => {
    const t = inResearch([page("p1", "Runbook"), ...manyBlocks("p1", 30)], undefined, {
      height: () => 12,
    });
    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("Paragraph 28");
    t.reply("space.search", {
      results: [
        {
          pageId: "p1",
          title: "Runbook",
          snippet: "Paragraph 28",
          matchedIn: "body",
          blockId: "b28",
        },
      ],
    });
    await t.controller.settled();

    t.select("searchHit:p1");
    // Fake timers from here, so a clock that clears the mark would fire below.
    jest.useFakeTimers();
    try {
      t.controller.dispatch("space.activate", {});
    } finally {
      // Advance well past any lifetime a timer could give the mark.
      jest.advanceTimersByTime(60_000);
      jest.useRealTimers();
    }

    expect(t.view().view).toBe("page");
    const visibleKeys = t.view().rows.map((row) => row.key);
    expect(visibleKeys).toContain("block:b28");
    expect(visibleKeys).not.toContain("block:b1");
    const target = t.view().rows.find((row) => row.key === "block:b28");
    expect(target?.selected).toBe(true);
    expect(target?.highlighted).toBe(true);

    // With no input the mark stays; the first selection move clears it.
    expect(t.view().rows.find((row) => row.key === "block:b28")?.highlighted).toBe(true);
    t.controller.dispatch("space.previous", {});
    expect(t.view().rows.some((row) => row.highlighted)).toBe(false);
    t.controller.dispose();
  });

  test("opening a search hit whose block was deleted opens at the top without a highlight", async () => {
    const t = inResearch([page("p1", "Runbook"), ...manyBlocks("p1", 30)], undefined, {
      height: () => 12,
    });
    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("Paragraph 28");
    t.reply("space.search", {
      results: [
        {
          pageId: "p1",
          title: "Runbook",
          snippet: "Paragraph 28",
          matchedIn: "body",
          blockId: "b-gone",
        },
      ],
    });
    await t.controller.settled();

    t.select("searchHit:p1");
    t.controller.dispatch("space.activate", {});

    expect(t.view().view).toBe("page");
    expect(t.view().rows[0]?.key).toBe("block:b1");
    expect(t.view().rows.some((row) => row.highlighted)).toBe(false);
    t.controller.dispose();
  });

  test("opening a title-only search hit (blockId null) opens at the top without a highlight", async () => {
    const t = inResearch([page("p1", "Runbook"), ...manyBlocks("p1", 30)], undefined, {
      height: () => 12,
    });
    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("Runbook");
    t.reply("space.search", {
      results: [
        {
          pageId: "p1",
          title: "Runbook",
          snippet: "",
          matchedIn: "title",
          blockId: null,
        },
      ],
    });
    await t.controller.settled();

    t.select("searchHit:p1");
    t.controller.dispatch("space.activate", {});

    expect(t.view().view).toBe("page");
    expect(t.view().rows[0]?.key).toBe("block:b1");
    expect(t.view().rows.some((row) => row.highlighted)).toBe(false);
    t.controller.dispose();
  });

  test("waits on the page's blocks loading rather than a timer before scrolling to the hit", async () => {
    const t = setup(undefined, { height: () => 12 });
    t.controller.dispatch("space.open", {});
    t.send("spaces", snapshot(1, [space("s1", "Research")]));
    t.select("space:s1");
    t.controller.dispatch("space.activate", {});
    // Send part 0 of the Space snapshot with the page, NOT done yet (blocks arrive in part 1).
    t.send("space:s1", {
      type: "snapshot",
      part: 0,
      done: false,
      offset: 1,
      rows: [page("p1", "Runbook")],
    });
    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("Paragraph 28");
    t.reply("space.search", {
      results: [
        {
          pageId: "p1",
          title: "Runbook",
          snippet: "Paragraph 28",
          matchedIn: "body",
          blockId: "b28",
        },
      ],
    });
    await t.controller.settled();

    t.select("searchHit:p1");
    t.controller.dispatch("space.activate", {});
    expect(t.view().view).toBe("page");
    expect(t.view().status).toBe("loading");

    // Reveal waits on the load, not on a timer.
    await Bun.sleep(90);
    t.send("space:s1", {
      type: "snapshot",
      part: 1,
      done: true,
      offset: 1,
      rows: manyBlocks("p1", 30),
    });

    expect(t.view().status).toBe("ready");
    const target = t.view().rows.find((row) => row.key === "block:b28");
    expect(target?.selected).toBe(true);
    expect(target?.highlighted).toBe(true);
    t.controller.dispose();
  });

  const hit = (blockId: string | null, matchedIn = blockId ? "body" : "title") => ({
    results: [{ pageId: "p1", title: "Runbook", snippet: "", matchedIn, blockId }],
  });

  test("a title-only hit on the page already open goes to its top and drops the old mark", async () => {
    const t = inResearch([page("p1", "Runbook"), ...manyBlocks("p1", 30)], undefined, {
      height: () => 12,
    });
    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("Paragraph 28");
    t.reply("space.search", hit("b28"));
    await t.controller.settled();
    t.select("searchHit:p1");
    t.controller.dispatch("space.activate", {});
    expect(t.view().rows.find((row) => row.key === "block:b28")?.highlighted).toBe(true);

    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("Runbook");
    t.reply("space.search", hit(null));
    await t.controller.settled();
    t.select("searchHit:p1");
    t.controller.dispatch("space.activate", {});

    expect(t.view().rows[0]?.key).toBe("block:b1");
    expect(t.view().rows.some((row) => row.highlighted)).toBe(false);
    expect(t.view().rows.find((row) => row.selected)?.key).toBe("block:b1");
    t.controller.dispose();
  });

  test("selecting another key drops the mark; selecting the marked key again keeps it", async () => {
    const t = inResearch([page("p1", "Runbook"), ...manyBlocks("p1", 30)], undefined, {
      height: () => 12,
    });
    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("Paragraph 28");
    t.reply("space.search", hit("b28"));
    await t.controller.settled();
    t.select("searchHit:p1");
    t.controller.dispatch("space.activate", {});

    t.select("block:b28");
    expect(t.view().rows.find((row) => row.key === "block:b28")?.highlighted).toBe(true);
    t.select("block:b27");
    expect(t.view().rows.some((row) => row.highlighted)).toBe(false);
    t.controller.dispose();
  });

  test("a deferred hit that settles on a trashed page says so and marks nothing", async () => {
    const t = setup(undefined, { height: () => 12 });
    t.controller.dispatch("space.open", {});
    t.send("spaces", snapshot(1, [space("s1", "Research")]));
    t.select("space:s1");
    t.controller.dispatch("space.activate", {});
    t.send("space:s1", { type: "snapshot", part: 0, done: false, offset: 0, rows: [] });
    t.controller.dispatch("space.search", {});
    t.asks.at(-1)!.onSubmit("Paragraph 28");
    t.reply("space.search", hit("b28"));
    await t.controller.settled();
    t.select("searchHit:p1");
    t.controller.dispatch("space.activate", {});

    t.send("space:s1", {
      type: "snapshot",
      part: 1,
      done: true,
      offset: 0,
      rows: [page("p1", "Runbook", { trashedAt: at }), ...manyBlocks("p1", 30)],
    });

    expect(t.statuses.some((text) => text.includes("is in the trash"))).toBe(true);
    expect(t.view().rows.some((row) => row.highlighted)).toBe(false);
    t.controller.dispose();
  });
});

describe("a page's blocks", () => {
  const kinded = (id: string, order: string, fields: Record<string, unknown>) =>
    ["block", id, { ...block(id, "p1", "", order)[2], ...fields }] as const;
  const SECTION = [
    kinded("d", "a", { kind: "details", text: "Logs" }),
    kinded("in", "b", { text: "Tagged." }),
    kinded("e", "c", { kind: "details_end" }),
    kinded("after", "d", { text: "Shipped." }),
  ];
  const onPage = (
    rows: Parameters<typeof inResearch>[0],
    extra: Partial<SpaceControllerOptions> = {},
  ) => {
    const t = inResearch([page("p1", "Notes"), ...rows], undefined, extra);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    return t;
  };
  const settle = async () => {
    for (let turn = 0; turn < 10; turn += 1) await Promise.resolve();
  };
  const input = (t: ReturnType<typeof setup>, method: string) =>
    t.calls.filter((call) => call.method === method).map((call) => call.payload);

  test("a click opens a section and another closes it, and a stream change leaves it so", () => {
    const t = onPage(SECTION);
    expect(t.texts("block")).toEqual(["▸ Logs", "Shipped."]);
    t.controller.dispatch("space.press", { key: "block:d" });
    t.send("space:s1", events([11, "block", "after", { s: { text: "Out." } }]));
    expect(t.texts("block")).toEqual(["▾ Logs", "Tagged.", "└ end of Logs", "Out."]);
    t.controller.dispatch("space.press", { key: "block:d" });
    expect(t.texts("block")).toEqual(["▸ Logs", "Out."]);
  });

  test("a block added on a closed section goes after all of it, on an open one inside it", () => {
    const t = onPage(SECTION);
    const add = () => {
      t.select("block:d");
      t.controller.dispatch("space.new", {});
      t.menus.at(-1)!.onChoose("divider");
      return input(t, "space.block.insert").at(-1);
    };
    expect(add()).toMatchObject({ afterBlockId: "e" });
    t.controller.dispatch("space.press", { key: "block:d" });
    expect(add()).toMatchObject({ afterBlockId: "d" });
  });

  test("an edit under way outlives the page being left, and goes to the block it was for", async () => {
    const t = onPage([block("b1", "p1", "Ship", "a")]);
    t.select("block:b1");
    t.controller.dispatch("space.edit", {});
    t.controller.dispatch("space.back", {});
    t.send("space:s1", events([11, "block", "b1", { s: { text: "Ship now", revision: 2 } }]));
    t.asks.at(-1)!.onSubmit("Ship it");
    // From the words it was opened on, so the MC merges it with what came meanwhile.
    expect(input(t, "space.block.update")).toEqual([
      { spaceId: "s1", blockId: "b1", text: "Ship it", baseRevision: 0, baseText: "Ship" },
    ]);
    t.refuse("space.block.update", new Error("The connection to the MC was lost."));
    await settle();
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    expect(t.texts("draft")[0]).toEndWith("Ship it");
  });

  test("words for a block deleted meanwhile are added as a new block", () => {
    const t = onPage([block("b1", "p1", "Ship", "a")]);
    t.select("block:b1");
    t.controller.dispatch("space.edit", {});
    t.send("space:s1", events([11, "block", "b1", { d: true }]));
    t.asks.at(-1)!.onSubmit("Ship it");
    expect(input(t, "space.block.update")).toEqual([]);
    expect(input(t, "space.block.insert")).toEqual([
      { spaceId: "s1", pageId: "p1", kind: "paragraph", text: "Ship it" },
    ]);
  });

  test("a refused draft is opened again as typed, from the words it started from", async () => {
    const t = onPage([block("b1", "p1", "Ship", "a")]);
    t.select("block:b1");
    t.controller.dispatch("space.edit", {});
    t.asks.at(-1)!.onSubmit("Ship it");
    t.refuse("space.block.update", new Error("The connection to the MC was lost."));
    await settle();
    const draft = t.view().rows.find((row) => row.kind === "draft")!;
    t.select(draft.key);
    t.controller.dispatch("space.edit", {});
    expect(t.asks.at(-1)!.value).toBe("Ship it");
    t.asks.at(-1)!.onSubmit("Ship it!");
    expect(input(t, "space.block.update").at(-1)).toMatchObject({
      text: "Ship it!",
      baseText: "Ship",
    });
    expect(t.texts("draft")).toEqual([]);
  });

  const lost = new Error("The connection to the MC was lost.");
  const inDeck = (extra: Partial<SpaceControllerOptions> = {}) => {
    const rows = [deck("d1", "Pitch"), slide("a", "Intro", "a", "Hello"), slide("b", "Plan", "b")];
    const t = inResearch(rows, undefined, extra);
    t.select("deck:d1");
    t.controller.dispatch("space.activate", {});
    return t;
  };
  const inSlide = (t: ReturnType<typeof setup>, title: string, body: string) => {
    t.select("slide:a");
    t.controller.dispatch("space.edit", {});
    t.asks.at(-1)!.onSubmit(title);
    t.asks.at(-1)!.onSubmit(body);
  };

  test("a slide's refused title and body are kept under it, opened as typed and saved again", async () => {
    const t = inDeck();
    inSlide(t, "Welcome", "Hi\\nall");
    expect(input(t, "space.slide.update")).toEqual([
      { spaceId: "s1", slideId: "a", title: "Welcome" },
    ]);
    t.refuse("space.slide.update", lost);
    await settle();
    t.refuse("space.slide.update", lost);
    await settle();
    expect(t.statuses.at(-1)).toBe("The connection to the MC was lost.");
    expect(t.view().rows.map((row) => row.key.split(":")[0])).toEqual([
      "slide",
      "slide",
      "draft",
      "draft",
      "slide",
    ]);
    const body = t.view().rows.findLast((row) => row.kind === "draft")!;
    t.select(body.key);
    t.controller.dispatch("space.activate", {});
    expect(t.asks.at(-1)!.value).toBe("Hi\\nall");
    t.asks.at(-1)!.onSubmit("Hi\\nyou");
    expect(input(t, "space.slide.update").at(-1)).toMatchObject({ body: "Hi\nyou" });
    expect(t.texts("draft")).toHaveLength(1);
  });

  test("words another client gave a slide are not written over until the user saves again", async () => {
    const t = inDeck();
    t.select("slide:a");
    t.controller.dispatch("space.edit", {});
    t.send("space:s1", events([11, "slide", "a", { s: { title: "Theirs" } }]));
    t.asks.at(-1)!.onSubmit("Mine");
    await settle();
    expect(input(t, "space.slide.update")).toEqual([]);
    expect(t.statuses.at(-1)).toContain("changed meanwhile");
    t.select(t.view().rows.find((row) => row.kind === "draft")!.key);
    t.controller.dispatch("space.activate", {});
    t.asks.at(-1)!.onSubmit("Mine");
    expect(input(t, "space.slide.update")).toEqual([
      { spaceId: "s1", slideId: "a", title: "Mine" },
    ]);
  });

  test("text for a slide or a deck that is gone is offered, and written nowhere by itself", async () => {
    const copied: string[] = [];
    const t = inDeck({ copy: (text) => copied.push(text) > 0 });
    inSlide(t, "Intro", "Mine");
    t.send("space:s1", events([11, "slide", "a", { d: true }]));
    t.refuse("space.slide.update", new Error("This slide does not exist."));
    await settle();
    expect(input(t, "space.slide.insert")).toEqual([]);
    const key = t.view().rows.at(-1)!.key;
    expect(t.texts("draft")[0]).toEndWith("Mine");
    t.select(key);
    t.controller.dispatch("space.activate", {});
    t.asks.at(-1)!.onSubmit("Mine");
    expect(input(t, "space.slide.insert")).toEqual([
      { spaceId: "s1", deckId: "d1", title: "", body: "Mine" },
    ]);
    t.refuse("space.slide.insert", lost);
    await settle();
    t.send("space:s1", events([12, "slide", "b", { d: true }], [13, "deck", "d1", { d: true }]));
    expect(t.view().view).toBe("pages");
    t.select(t.view().rows.find((row) => row.kind === "draft")!.key);
    const asked = t.asks.length;
    t.controller.dispatch("space.activate", {});
    expect(t.asks).toHaveLength(asked);
    expect(t.statuses.at(-1)).toContain("Its page is gone");
    t.controller.dispatch("space.copyBlock", {});
    expect(copied).toEqual(["Mine"]);
    t.controller.dispatch("space.delete", {});
    expect(t.texts("draft")).toEqual([]);
  });

  test("a slide whose answer was lost goes from what is not saved once the deck has it", async () => {
    const t = inDeck();
    t.select("slide:b");
    t.controller.dispatch("space.new", {});
    t.asks.at(-1)!.onSubmit("Costs");
    t.refuse("space.slide.insert", lost);
    await settle();
    expect(t.texts("draft")).toHaveLength(1);
    const { key } = t.view().rows.find((row) => row.kind === "draft")!;
    t.select(key);
    t.controller.dispatch("space.activate", {});
    t.send("space:s1", events([11, "slide", "c", { s: slide("c", "Costs", "c")[2] }]));
    expect(t.texts("draft")).toEqual([]);
    // The prompt was still open on it.
    t.asks.at(-1)!.onSubmit("Costs");
    expect(input(t, "space.slide.insert")).toHaveLength(1);
  });

  test("a block whose answer was lost goes from what is not saved once the page has it", async () => {
    const t = inResearch([
      page("p1", "Roadmap"),
      kinded("one", "a", { kind: "bullet", text: "One" }),
    ]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.select("block:one");
    t.controller.dispatch("space.edit", {});
    t.send("space:s1", events([11, "block", "one", { d: true }]));
    t.asks.at(-1)!.onSubmit("Mine");
    t.refuse("space.block.insert", lost);
    await settle();
    expect(t.texts("draft")).toHaveLength(1);
    const [, , added] = kinded("two", "a", { kind: "bullet", text: "Mine" });
    t.send("space:s1", events([12, "block", "two", { s: added }]));
    expect(t.texts("draft")).toEqual([]);
  });

  test("a refused comment is offered under its block, and said about the page once that is gone", async () => {
    const t = inResearch([page("p1", "Roadmap"), kinded("one", "a", { text: "One" })]);
    t.select("page:p1");
    t.controller.dispatch("space.activate", {});
    t.select("block:one");
    t.controller.dispatch("space.comment", {});
    expect(t.asks.at(-1)!.label).toBe("comment");
    t.asks.at(-1)!.onSubmit("Which week?");
    t.refuse("space.comment.add", new Error("refused"));
    await settle();
    expect(t.texts("draft")[0]).toEndWith("Which week?");
    t.send("space:s1", events([11, "block", "one", { d: true }]));
    t.select(t.view().rows.find((row) => row.kind === "draft")!.key);
    t.controller.dispatch("space.activate", {});
    expect(t.asks.at(-1)!.value).toBe("Which week?");
    t.asks.at(-1)!.onSubmit("Which week?");
    const said = { spaceId: "s1", pageId: "p1", body: "Which week?" };
    expect(input(t, "space.comment.add")).toEqual([
      { ...said, blockId: "one" },
      { ...said, blockId: null },
    ]);
    // Lost on its way back: it is looked for on the page, not on the block that is gone.
    t.refuse("space.comment.add", new Error("The connection was lost."));
    await settle();
    const comment = (at: number, id: string, blockId: string | null) =>
      [
        at,
        "comment",
        id,
        { s: { ...said, id, blockId, author: { type: "user" }, resolvedAt: null } },
      ] as const;
    t.send("space:s1", events([...comment(12, "c1", "one")]));
    expect(t.texts("draft")).toHaveLength(1);
    t.send("space:s1", events([...comment(13, "c2", null)]));
    expect(t.texts("draft")).toEqual([]);
    // Nothing was typed, so there is nothing to keep.
    t.controller.dispatch("space.comment", {});
    t.asks.at(-1)!.onSubmit("");
    t.refuse("space.comment.add", new Error("A comment needs a body."));
    await settle();
    expect(t.statuses.at(-1)).toBe("A comment needs a body.");
    expect(t.texts("draft")).toEqual([]);
  });

  test("a new slide the MC refuses keeps its title", async () => {
    const t = inDeck();
    t.select("slide:a");
    t.controller.dispatch("space.new", {});
    t.asks.at(-1)!.onSubmit("Costs");
    t.refuse("space.slide.insert", lost);
    await settle();
    t.select(t.view().rows.find((row) => row.kind === "draft")!.key);
    t.controller.dispatch("space.activate", {});
    expect(t.asks.at(-1)!.value).toBe("Costs");
    t.asks.at(-1)!.onSubmit("Costs");
    expect(input(t, "space.slide.insert").at(-1)).toEqual({
      spaceId: "s1",
      deckId: "d1",
      title: "Costs",
      body: "",
      afterSlideId: "a",
    });
  });

  const ITEMS = [
    kinded("one", "a", { kind: "bullet", text: "One" }),
    kinded("two", "b", { kind: "bullet", text: "Two" }),
    kinded("under", "c", { kind: "bullet", text: "Under", depth: 1 }),
    kinded("last", "d", { kind: "bullet", text: "Last" }),
  ];
  const depths = (t: ReturnType<typeof setup>) =>
    input(t, "space.block.update").map((sent) => {
      const { blockId, depth } = sent as { blockId: string; depth: number };
      return [blockId, depth];
    });
  /** Answers the one save on its way as the MC does. */
  const land = async (t: ReturnType<typeof setup>, revision: number) => {
    const [blockId, depth] = depths(t).at(-1)!;
    const now = ITEMS.find(([, id]) => id === blockId)![2];
    t.reply("space.block.update", { block: { ...now, depth, revision } });
    await settle();
  };

  test("Tab twice moves an item and what is under it twice, the second from the first's result", async () => {
    const t = onPage([kinded("zero", "Z", { kind: "bullet" }), ...ITEMS.slice(1)]);
    t.select("block:two");
    t.controller.dispatch("space.indent", {});
    t.controller.dispatch("space.outdent", {});
    for (let revision = 1; revision <= 4; revision += 1) await land(t, revision);
    expect(depths(t)).toEqual([
      ["two", 1],
      ["under", 2],
      ["two", 0],
      ["under", 1],
    ]);
  });

  test("an item the MC refuses to move leaves what is under it, and one half moved says so", async () => {
    const t = onPage(ITEMS);
    t.select("block:two");
    t.controller.dispatch("space.indent", {});
    t.refuse("space.block.update", lost);
    await settle();
    expect(depths(t)).toEqual([["two", 1]]);
    expect(t.statuses.at(-1)).toBe("The connection to the MC was lost.");
    t.controller.dispatch("space.indent", {});
    await land(t, 1);
    t.refuse("space.block.update", lost);
    await settle();
    expect(t.statuses.at(-1)).toContain("refused to move all under it");
  });

  test("leaving the Space while a list moves does not leave it half moved", async () => {
    const t = onPage(ITEMS);
    t.select("block:two");
    t.controller.dispatch("space.indent", {});
    t.controller.dispatch("space.back", {});
    t.controller.dispatch("space.back", {});
    await land(t, 1);
    expect(input(t, "space.block.update").at(-1)).toEqual({
      spaceId: "s1",
      blockId: "under",
      depth: 2,
    });
  });

  const GRID = [
    ["Name", "Role"],
    ["Ada", "Lead"],
    ["Bo", "Dev"],
  ];
  const TABLE = kinded("t", "a", { kind: "table", table: { rows: GRID, align: [] }, revision: 4 });
  const pickLabel = (t: ReturnType<typeof setup>, label: string) => {
    const menu = t.menus.at(-1)!;
    menu.onChoose(menu.options.find((option) => option.label === label)!.value);
  };
  const editCell = (t: ReturnType<typeof setup>) => {
    t.select("block:t");
    t.controller.dispatch("space.blockMenu", {});
    pickLabel(t, "Change a cell…");
    t.menus.at(-1)!.onChoose("2");
    t.menus.at(-1)!.onChoose("1");
  };

  test("a cell and a row are placed in the table as it is when the edit lands, at that revision", async () => {
    const t = onPage([TABLE]);
    editCell(t);
    const rows = [GRID[0]!, ["Cy", "Ops"], ...GRID.slice(1)];
    t.send(
      "space:s1",
      events([11, "block", "t", { s: { table: { rows, align: [] }, revision: 5 } }]),
    );
    t.asks.at(-1)!.onSubmit("Design");
    expect(input(t, "space.block.editTable")).toEqual([
      {
        spaceId: "s1",
        blockId: "t",
        edit: { type: "setCell", row: 3, column: 1, text: "Design" },
        baseRevision: 5,
      },
    ]);
    // A second edit waits for the first, and is made from what it stored.
    t.controller.dispatch("space.blockMenu", {});
    pickLabel(t, "Add a row…");
    t.menus.at(-1)!.onChoose("1");
    expect(input(t, "space.block.editTable")).toHaveLength(1);
    const stored = { ...TABLE[2], table: { rows, align: [] }, revision: 6 };
    t.reply("space.block.editTable", { block: stored });
    await settle();
    expect(input(t, "space.block.editTable").at(-1)).toMatchObject({
      edit: { type: "insertRow", at: 2 },
      baseRevision: 6,
    });
  });

  test("a cell refused because the table changed keeps what was typed, says why, and is tried on the new table", async () => {
    const t = onPage([TABLE]);
    editCell(t);
    t.asks.at(-1)!.onSubmit("Design");
    const why = "This table changed since revision 4 (it is at 5).";
    t.refuse("space.block.editTable", new Error(why));
    await settle();
    expect(t.statuses.at(-1)).toBe(why);
    expect(t.texts("draft")[0]).toContain("Design");
    const rows = [...GRID.slice(0, 1), ["Cy", "Ops"], ...GRID.slice(1)];
    t.send(
      "space:s1",
      events([11, "block", "t", { s: { table: { rows, align: [] }, revision: 5 } }]),
    );
    t.select(t.view().rows.find((row) => row.kind === "draft")!.key);
    t.controller.dispatch("space.activate", {});
    expect(t.asks.at(-1)!.value).toBe("Design");
    t.asks.at(-1)!.onSubmit("Design");
    expect(input(t, "space.block.editTable").at(-1)).toMatchObject({
      edit: { type: "setCell", row: 3, column: 1, text: "Design" },
      baseRevision: 5,
    });
  });

  const inIllustrated = () => {
    const t = setup("http://mc.test", { drawsImages: true });
    t.controller.dispatch("space.open", {});
    t.send("spaces", snapshot(1, [space("s1", "Research")]));
    t.select("space:s1");
    t.controller.dispatch("space.activate", {});
    const [kind, id, fields] = slide("a", "Intro", "a", "Hello");
    const fox = { id: "i1", spaceId: "s1", name: "fox.png", prompt: null, trashedAt: null };
    t.send(
      "space:s1",
      snapshot(10, [
        deck("d1", "Pitch"),
        [kind, id, { ...fields, imageId: "i1" }],
        slide("b", "Plan", "b"),
        ["image", "i1", fox],
      ]),
    );
    t.select("deck:d1");
    t.controller.dispatch("space.activate", {});
    return t;
  };

  test("a slide's image is drawn when asked for, and Esc goes back to where it was asked", async () => {
    const t = inIllustrated();
    expect(t.view().rows.map((row) => row.text.trim())).toContain("[image: fox.png]");
    t.controller.dispatch("space.present", {});
    await settle();
    expect(t.fetched).toEqual([]);
    t.controller.dispatch("space.images", {});
    t.reply("assets.createUrl", { relativeUrl: "/signed/fox.png" });
    await settle();
    expect([t.view().view, ...t.fetched]).toEqual(["image", "http://mc.test/signed/fox.png"]);
    t.controller.dispatch("space.back", {});
    expect(t.view().view).toBe("present");
    t.controller.dispatch("space.next", {});
    t.controller.dispatch("space.images", {});
    expect(t.view().view).toBe("present");
    expect(t.statuses.at(-1)).toStartWith("This slide has no image");
  });

  test("a slide or a deck deleted while its image is on show is not gone back to", () => {
    const t = inIllustrated();
    t.controller.dispatch("space.present", {});
    t.controller.dispatch("space.images", {});
    t.send("space:s1", events([11, "slide", "a", { d: true }]));
    expect(t.view().view).toBe("image");
    t.controller.dispatch("space.back", {});
    expect([t.view().view, t.view().rows[0]!.text]).toEqual(["present", "Plan"]);
    const gone = inIllustrated();
    gone.select("slide:a");
    gone.controller.dispatch("space.press", { key: "slide:a" });
    expect(gone.view().view).toBe("image");
    gone.send("space:s1", events([11, "deck", "d1", { d: true }]));
    expect(gone.view().view).toBe("pages");
  });

  test("an image is fetched by a second click, never by one that only selects it", async () => {
    const t = onPage(
      [
        block("b1", "p1", "Ship", "a"),
        kinded("i", "b", { kind: "image", url: "https://example.com/a.png" }),
        kinded("f", "c", { kind: "image", url: "file:///home/ada/key.png" }),
      ],
      { drawsImages: true },
    );
    t.controller.dispatch("space.press", { key: "block:i" });
    await settle();
    expect(t.fetched).toEqual([]);
    t.controller.dispatch("space.press", { key: "block:i" });
    await settle();
    expect([t.view().view, ...t.fetched]).toEqual(["image", "https://example.com/a.png"]);
    t.controller.dispatch("space.back", {});
    t.select("block:f");
    t.controller.dispatch("space.activate", {});
    await settle();
    expect([t.view().view, t.fetched.length]).toEqual(["page", 1]);
    expect(t.statuses.at(-1)).toBe("Only an image from the web can be shown here.");
  });

  test("a terminal that draws no images fetches none", async () => {
    const t = onPage([kinded("i", "a", { kind: "image", url: "https://example.com/a.png" })]);
    t.select("block:i");
    t.controller.dispatch("space.activate", {});
    await settle();
    expect([t.view().view, t.fetched.length]).toEqual(["page", 0]);
  });
});
