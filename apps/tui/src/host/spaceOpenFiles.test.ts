// A project's slide decks and images opened from their files, on this machine and on another
// that has the same project, Space, deck and image ids.
import { describe, expect, test } from "bun:test";
import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";

import { hasControls } from "../controlCharacters.ts";
import type { MachineOfKey } from "../connection.ts";
import type { AskSpec } from "./askState.ts";
import type { PickRequest } from "./composerState.ts";
import type { SpaceClient } from "./spaceMachines.ts";
import {
  createSpaceController,
  type SpaceControllerOptions,
  type TuiSpaceState,
} from "./spaceState.ts";

const at = "2026-07-15T12:00:00.000Z";
const later = "2026-07-15T12:00:05.000Z";
const LAUNCH = "slides/launch.md";
const LOGO = "assets/logo.png";
const entity = (id: string, fields: Record<string, unknown>) => ({
  id,
  createdAt: at,
  updatedAt: at,
  ...fields,
});
const fileAt = (path: string, fields: object = {}) => ({
  projectId: "p1",
  path,
  hash: "one",
  size: 8,
  missing: false,
  ...fields,
});
const deck = (fields: object = {}) =>
  entity("d1", {
    spaceId: "ps1",
    title: "Launch",
    trashedAt: null,
    file: fileAt(LAUNCH, { conflictAt: null, ...fields }),
  });
const slide = (title: string, updatedAt = at) => ({
  ...entity("sl1", { deckId: "d1", title, body: "", order: "a" }),
  updatedAt,
});
const image = (fields: object = {}) =>
  entity("i1", {
    spaceId: "ps1",
    name: "logo.png",
    prompt: null,
    trashedAt: null,
    file: fileAt(LOGO, fields),
  });
type Row = readonly [string, string, Record<string, unknown>];
const settle = async () => {
  for (let turn = 0; turn < 30; turn += 1) await Promise.resolve();
};

/** One MC with the project, its deck and its image. */
function fakeMc(name: string) {
  const calls: Array<{ readonly method: string; readonly payload: unknown }> = [];
  const follows: Array<{ stream: string; frame: (frame: EntityStreamFrame) => void }> = [];
  const mc = {
    calls,
    fetched: [] as string[],
    list: {
      config: "project",
      files: [{ relativePath: "README.md", kind: "page", page: null }],
      decks: [{ relativePath: LAUNCH, missing: false, deck: null }],
      images: [{ relativePath: LOGO, missing: false, image: null }],
      spaceId: "ps1",
    } as Record<string, unknown>,
    answers: {} as Record<string, (payload: any) => unknown>,
    sent: (method: string) =>
      calls.filter((call) => call.method === method).map((call) => call.payload),
    /** Tells whoever follows `stream` all it holds. */
    tell: (rows: ReadonlyArray<Row>, stream = "space:ps1") =>
      follows
        .findLast((follow) => follow.stream === stream)!
        .frame({ type: "snapshot", part: 0, done: true, offset: 1, rows }),
    client: {
      mcCall: async (method: string, payload: any) => {
        calls.push({ method, payload });
        const answer = mc.answers[method];
        if (answer) return answer(payload);
        if (method === "space.files.list") return mc.list;
        if (method === "space.list") return { spaces: [] };
        if (method === "space.page.agentTarget") return { projectId: "p1" };
        if (method === "assets.createUrl")
          return { relativeUrl: `/${name}/${mc.sent(method).length}` };
        if (method === "space.files.open") {
          const opened =
            payload.relativePath === LAUNCH
              ? { kind: "deck", deck: deck() }
              : { kind: "image", image: image() };
          return { spaceId: "ps1", created: true, ...opened };
        }
        throw new Error(`refused: ${method}`);
      },
      subscribeMcStream: (stream: string, frame: (frame: EntityStreamFrame) => void) => {
        follows.push({ stream, frame });
        return () => {};
      },
      subscribeSpacePresence: () => () => {},
      uploadToMc: async () => {},
      getAttachmentImage: async (url: string) => {
        mc.fetched.push(url);
        return null;
      },
    } as unknown as SpaceClient,
  };
  return mc;
}

async function setup(extra: Partial<SpaceControllerOptions> = {}) {
  const here = fakeMc("here");
  const desktop = fakeMc("desktop");
  const statuses: string[] = [];
  const asks: AskSpec[] = [];
  const menus: PickRequest[] = [];
  const shown: Array<readonly [string, string]> = [];
  let state: TuiSpaceState | null = null;
  const controller = createSpaceController({
    client: {
      ...here.client,
      machineOf: (key) =>
        (key.startsWith("env2:")
          ? {
              client: desktop.client,
              id: key.slice(5),
              machine: { id: "env2", label: "desktop", online: true },
            }
          : { client: here.client, id: key, machine: null }) as MachineOfKey,
    },
    drawsImages: true,
    height: () => 30,
    width: () => 100,
    setOpen: () => {},
    publish: (next) => {
      state = next;
    },
    status: (text) => statuses.push(text),
    ask: (spec) => asks.push(spec),
    menu: (spec) => menus.push(spec),
    threads: () => [],
    projects: () => [
      { id: "p1", title: "docs" },
      { id: "env2:p1", title: "shop" },
    ],
    openThread: () => {},
    showFile: (projectId, path) => shown.push([projectId, path]),
    origin: "http://laptop.lan:3780",
    ...extra,
  });
  const dispatch = (action: string, value: Record<string, unknown> = {}) =>
    controller.dispatch(action, value);
  const view = () => state!;
  const texts = (kind?: string) =>
    view()
      .rows.filter((row) => (kind === undefined || row.kind === kind) && row.first)
      .map((row) => row.text.slice(2).trim());
  const selected = () => view().rows.find((row) => row.selected)?.key;
  const press = (key: string) => {
    dispatch("space.select", { key });
    dispatch("space.activate");
  };
  // In the Space "Research", which the projects' sections are under.
  const research = [["space", "s1", entity("s1", { name: "Research" })]] as const;
  dispatch("space.open");
  here.tell(research, "spaces");
  await settle();
  press("space:s1");
  here.tell([], "space:s1");
  const open = async (projectId: string, path: string) => {
    dispatch("space.openProjectFile", { projectId, path });
    await settle();
  };
  return {
    here,
    desktop,
    statuses,
    asks,
    menus,
    shown,
    controller,
    dispatch,
    view,
    texts,
    selected,
    press,
    open,
  };
}

/** Lists a project's files again, as after a change of them. */
const relist = async (t: Awaited<ReturnType<typeof setup>>, projectId = "p1") => {
  t.controller.refreshSpaceFiles(projectId);
  await settle();
};

describe("a project's section", () => {
  test("lists decks and images beside the pages, each saying what it is", async () => {
    const t = await setup();
    for (const id of ["project:p1", "folder:p1|slides", "folder:p1|assets"]) t.press(id);
    expect(t.texts("file").toSorted()).toEqual([
      "README.md",
      "launch.md  · slide deck",
      "logo.png  · image",
    ]);
  });

  test("says which are missing, and opens what is left of them", async () => {
    const t = await setup();
    const opened = { spaceId: "ps1", deckId: "d1", title: "Launch" };
    const kept = { spaceId: "ps1", imageId: "i1", name: "logo.png" };
    t.here.list = {
      ...t.here.list,
      decks: [{ relativePath: LAUNCH, missing: true, deck: opened }],
      images: [{ relativePath: LOGO, missing: true, image: kept }],
    };
    await relist(t);
    t.press("project:p1");
    expect(t.texts("file")).toEqual([
      "README.md",
      "slides/launch.md · gone, its deck “Launch” is kept",
      "assets/logo.png · gone, its image “logo.png” is kept",
    ]);
    t.press("gone:p1|deck:d1");
    t.here.tell([
      ["deck", "d1", deck({ missing: true })],
      ["slide", "sl1", slide("Launch")],
    ]);
    expect(t.view().title).toStartWith("deck · Launch");
    expect(t.texts("label").join(" ")).toContain("The file is gone: the deck keeps what it said");
    t.dispatch("space.back");
    expect(t.selected()).toBe("gone:p1|deck:d1");
    t.press("gone:p1|image:i1");
    t.here.tell([["image", "i1", image({ missing: true })]]);
    expect(t.view().view).toBe("images");
    expect(t.texts("image")[0]).toContain("gone: it shows as it last was");
    t.dispatch("space.files");
    expect(t.statuses.at(-1)).toBe("assets/logo.png is gone from the project.");
    t.dispatch("space.back");
    expect(t.selected()).toBe("gone:p1|image:i1");
  });

  test("a second click opens the file, as Enter does", async () => {
    const t = await setup();
    for (const id of ["project:p1", "folder:p1|slides"]) t.press(id);
    const click = () => t.dispatch("space.press", { key: `file:p1|${LAUNCH}` });
    click();
    await settle();
    expect(t.selected()).toBe(`file:p1|${LAUNCH}`);
    expect(t.here.sent("space.files.open")).toEqual([]);
    click();
    await settle();
    expect(t.here.sent("space.files.open")).toHaveLength(1);
  });

  test("the click that opens a deck does nothing in the deck", async () => {
    const t = await setup();
    const own = { ...deck(), id: "d2", spaceId: "s1", title: "Own", file: null };
    const pictured = { ...slide("One"), deckId: "d2", imageId: "i1" };
    t.here.tell(
      [
        ["page", "g1", entity("g1", { title: "Plan", parentPageId: null, trashedAt: null })],
        ["deck", "d2", own],
        ["slide", "sl1", pictured],
        ["image", "i1", { ...image(), file: null }],
      ],
      "space:s1",
    );
    // It was open before, on the slide its image is on.
    t.press("deck:d2");
    expect(t.selected()).toBe("slide:sl1");
    t.dispatch("space.back");
    t.dispatch("space.press", { key: "deck:d2" });
    expect(t.view().view).toBe("deck");
    expect(t.here.fetched).toEqual([]);
  });

  test("nor does the click that opens a page unfold what is on it", async () => {
    const t = await setup();
    const block = (id: string, kind: string, order: string) =>
      entity(id, { pageId: "g1", kind, text: "More", marker: "<details>", order, checked: false });
    t.here.tell(
      [
        ["page", "g1", entity("g1", { title: "Plan", parentPageId: null, trashedAt: null })],
        ["block", "b1", block("b1", "details", "a")],
        ["block", "b2", block("b2", "paragraph", "b")],
        ["block", "b3", block("b3", "details_end", "c")],
      ],
      "space:s1",
    );
    t.press("page:g1");
    t.dispatch("space.back");
    t.dispatch("space.press", { key: "page:g1" });
    expect(t.view().view).toBe("page");
    expect(t.texts("block")).toEqual(["▸ More"]);
  });

  test("a name with control characters reaches the screen without them", async () => {
    const t = await setup();
    const path = "a\u001b]52;c;eA==\u0007\nb.md";
    t.here.list = { ...t.here.list, decks: [{ relativePath: path, missing: false, deck: null }] };
    t.here.answers["space.files.open"] = () => ({ spaceId: "ps1", kind: "de\u001b[2Jck" });
    await relist(t);
    t.press("project:p1");
    t.press(`file:p1|${path}`);
    await settle();
    for (const text of [...t.texts(), t.statuses.at(-1)!]) {
      expect(hasControls(text)).toBe(false);
      expect(text).not.toContain("\n");
    }
  });
});

describe("opening a deck or an image", () => {
  test("a deck says which file it is, leads to it, and Esc is back on its row", async () => {
    const t = await setup();
    await t.open("p1", LAUNCH);
    expect(t.here.sent("space.files.open")).toEqual([{ projectId: "p1", relativePath: LAUNCH }]);
    expect(t.statuses.at(-1)).toBe("Opened slides/launch.md as the slide deck “Launch”.");
    t.here.tell([
      ["deck", "d1", deck()],
      ["slide", "sl1", slide("Launch")],
    ]);
    expect(t.texts("label")).toEqual(["File: slides/launch.md of docs · f opens it"]);
    t.dispatch("space.files");
    expect(t.shown).toEqual([["p1", LAUNCH]]);
    t.dispatch("space.back");
    expect(t.view().title).toBe("space · Research");
    expect(t.selected()).toBe(`file:p1|${LAUNCH}`);
  });

  test("an image is shown, says which file it is, and nothing offers to edit it", async () => {
    const t = await setup();
    await t.open("p1", LOGO);
    expect(t.view().view).toBe("image");
    t.here.tell([["image", "i1", image()]]);
    expect(t.view().title).toBe("image · logo.png · the file assets/logo.png of docs");
    t.dispatch("space.back");
    expect(t.texts("image")).toEqual(["logo.png  · the file assets/logo.png of docs"]);
    t.dispatch("space.edit");
    expect(t.asks).toEqual([]);
    expect(t.controller.commands().map(({ title }) => title)).toContain("Show the image's file");
    t.dispatch("space.back");
    expect(t.selected()).toBe(`file:p1|${LOGO}`);
  });

  test("a terminal that draws no images still says which it is", async () => {
    const t = await setup({ drawsImages: false });
    await t.open("p1", LOGO);
    t.here.tell([
      ["image", "i0", { ...image(), id: "i0", name: "another.png", file: null }],
      ["image", "i1", image()],
    ]);
    expect(t.view().view).toBe("images");
    expect(t.selected()).toBe("image:i1");
    expect(t.here.fetched).toEqual([]);
  });

  test("an image whose file is replaced is fetched again while it is on show", async () => {
    const t = await setup();
    await t.open("p1", LOGO);
    t.here.tell([["image", "i1", image()]]);
    await settle();
    expect(t.here.fetched).toEqual(["http://laptop.lan:3780/here/1"]);
    t.here.tell([["image", "i1", image({ hash: "two" })]]);
    await settle();
    expect(t.here.fetched).toEqual([
      "http://laptop.lan:3780/here/1",
      "http://laptop.lan:3780/here/2",
    ]);
    t.dispatch("space.back");
    expect(t.view().view).toBe("images");
  });

  test("a kind this client does not know is said in words, and nothing opens", async () => {
    const t = await setup();
    t.here.answers["space.files.open"] = () => ({ spaceId: "ps1", kind: "board", created: true });
    const before = t.view().title;
    await t.open("p1", LAUNCH);
    expect(t.statuses.at(-1)).toStartWith(
      "slides/launch.md opens as “board”, which this client does not know",
    );
    expect(t.view().title).toBe(before);
  });

  test("why the MC will not is said as it says it", async () => {
    const t = await setup();
    const message = "assets/logo.png cannot be shown. That file is not an image.";
    t.here.answers["space.files.open"] = () => {
      throw Object.assign(new Error("refused"), {
        detail: { _tag: "SpaceError", reason: "invalid", message },
      });
    };
    await t.open("p1", LOGO);
    expect(t.statuses.at(-1)).toBe(message);
  });

  test("an older MC opens its pages as before, and names no other kind", async () => {
    const t = await setup();
    const { decks: _decks, images: _images, ...older } = t.here.list;
    t.here.list = older;
    t.here.answers["space.page.openFile"] = () => ({
      spaceId: "ps1",
      page: entity("g1", { spaceId: "ps1", title: "Read me", trashedAt: null }),
      created: true,
    });
    await relist(t);
    t.press("project:p1");
    expect(t.texts("file")).toEqual(["README.md"]);
    await t.open("p1", "README.md");
    expect(t.here.sent("space.files.open")).toEqual([]);
    expect(t.statuses.at(-1)).toBe("Opened README.md as the page “Read me”.");
  });

  test("each is its own machine's, though both have the same ids", async () => {
    const t = await setup();
    await t.open("env2:p1", LOGO);
    t.desktop.tell([["image", "i1", image()]]);
    await settle();
    expect(t.desktop.sent("space.files.open")).toEqual([{ projectId: "p1", relativePath: LOGO }]);
    expect(t.desktop.sent("assets.createUrl")).toEqual([
      { resource: { _tag: "space-image", spaceId: "ps1", imageId: "i1" } },
    ]);
    expect(t.desktop.fetched).toHaveLength(1);
    t.dispatch("space.back");
    expect(t.texts("image")[0]).toEndWith("of shop on desktop");
    t.dispatch("space.back");
    expect(t.selected()).toBe(`file:env2:p1|${LOGO}`);
    await t.open("env2:p1", LAUNCH);
    t.desktop.tell([
      ["deck", "d1", deck()],
      ["slide", "sl1", slide("Launch")],
    ]);
    expect(t.view().title).toBe("deck · Launch · on desktop");
    t.dispatch("space.files");
    expect(t.shown).toEqual([["env2:p1", LAUNCH]]);
    for (const method of ["space.files.open", "assets.createUrl"])
      expect(t.here.sent(method)).toEqual([]);
  });

  test("the palette's picker names them, and only a page is copied into a Space", async () => {
    const t = await setup();
    t.dispatch("space.openProjectFile", { projectId: "p1" });
    await settle();
    expect(t.menus.at(-1)!.title).toBe("Open a file of docs");
    expect(t.menus.at(-1)!.options.map(({ label, description }) => [label, description])).toEqual([
      ["README.md", undefined],
      [LAUNCH, "slide deck"],
      [LOGO, "image"],
    ]);
    for (const id of ["project:p1", "folder:p1|slides"]) t.press(id);
    t.dispatch("space.select", { key: `file:p1|${LAUNCH}` });
    t.dispatch("space.copyPage");
    expect(t.statuses.at(-1)).toStartWith("slides/launch.md is a slide deck: only a page");
    expect(t.here.sent("space.page.openFile")).toEqual([]);
  });
});

describe("a scan", () => {
  const scanned = async (status: string) => {
    const t = await setup();
    const entries = [{ path: "docs/*.md", kind: "page" }];
    const others = [
      { path: "slides/*.md", kind: "deck" },
      { path: "assets/*.png", kind: "image" },
    ];
    t.here.answers["space.files.scan"] = () => ({ status, entries, others });
    t.dispatch("space.scanFiles", { projectId: "p1" });
    await settle();
    return t;
  };
  const kept = "Its decks and images stay as they are: slides/*.md (deck), assets/*.png (image).";

  test("names the decks and images it leaves alone", async () => {
    for (const status of ["written", "current", "empty"]) {
      expect((await scanned(status)).statuses.at(-1)).toEndWith(kept);
    }
  });

  test("so does the question whether to replace a section", async () => {
    const t = await scanned("kept");
    expect(t.menus.at(-1)!.options.at(-1)).toMatchObject({
      label: "Replace its pages with the scan's: docs/*.md",
      description: kept,
    });
  });
});

describe("editing a deck that is a file", () => {
  const WON = "The deck's file had changed, and the deck took the file: this edit was not made.";
  /** The deck open, its MC answering each edit as `answers` says. */
  const opened = async (answers: Record<string, (payload: any) => unknown>) => {
    const t = await setup();
    Object.assign(t.here.answers, answers);
    await t.open("p1", LAUNCH);
    t.here.tell([
      ["deck", "d1", deck()],
      ["slide", "sl1", slide("Launch")],
    ]);
    t.dispatch("space.select", { key: "slide:sl1" });
    return t;
  };
  const retitle = async (t: Awaited<ReturnType<typeof setup>>) => {
    t.dispatch("space.edit");
    t.asks.at(-1)!.onSubmit("My title");
    await settle();
  };
  const updated =
    (fields: object = {}) =>
    ({ title }: { title: string }) => ({ slide: slide(title, later), ...fields });

  test("words the file won over stay, whatever the deck says of itself since", async () => {
    const reply = Promise.withResolvers<unknown>();
    const t = await opened({ "space.slide.update": () => reply.promise });
    await retitle(t);
    // Another Space is open when the answer comes, and an edit after it cleared the conflict.
    t.dispatch("space.back");
    reply.resolve(updated({ fileWon: true })({ title: "My title" }));
    await settle();
    expect(t.statuses.at(-1)).toBe(WON);
    await t.open("p1", LAUNCH);
    t.here.tell([
      ["deck", "d1", deck({ hash: "three" })],
      ["slide", "sl1", slide("From the file", later)],
    ]);
    expect(t.texts("slide")).toEqual(["1. From the file"]);
    expect(t.texts("draft")[0]).toEndWith("My title");
    t.here.answers["space.slide.update"] = updated();
    t.dispatch("space.select", { key: t.view().rows.find((row) => row.kind === "draft")!.key });
    await retitle(t);
    expect(t.here.sent("space.slide.update")).toHaveLength(2);
    expect(t.texts("draft")).toEqual([]);
  });

  test("so do those of a new slide", async () => {
    const t = await opened({
      "space.slide.insert": ({ title }) => ({
        slide: { ...slide(title), id: "sl2" },
        fileWon: true,
      }),
    });
    t.dispatch("space.new");
    t.asks.at(-1)!.onSubmit("Mine");
    await settle();
    expect(t.statuses.at(-1)).toBe(WON);
    expect(t.texts("draft")[0]).toEndWith("Mine");
  });

  test("a new slide that was made is done with, though it was deleted since", async () => {
    const t = await opened({
      "space.slide.insert": ({ title }) => ({ slide: { ...slide(title), id: "sl2" } }),
    });
    t.dispatch("space.new");
    t.asks.at(-1)!.onSubmit("Mine");
    await settle();
    expect(t.controller.settled()).resolves.toBeUndefined();
    t.dispatch("space.back");
    await t.open("p1", LAUNCH);
    t.here.tell([["deck", "d1", deck()]]);
    expect(t.texts("draft")).toEqual([]);
  });

  test("a move or a deletion the file won over is said", async () => {
    const t = await opened({
      "space.slide.delete": () => ({ slideId: "sl1", fileWon: true }),
      "space.slide.move": () => ({ slide: slide("Launch"), fileWon: true }),
    });
    t.dispatch("space.delete");
    await settle();
    expect(t.statuses.at(-1)).toBe(WON);
    t.statuses.length = 0;
    t.dispatch("space.move");
    t.menus.at(-1)!.onChoose("");
    await settle();
    expect(t.statuses.at(-1)).toBe(WON);
  });

  test("an answer that says nothing of the file, as an older MC's, is an edit that was made", async () => {
    const t = await opened({ "space.slide.update": updated() });
    await retitle(t);
    t.here.tell([
      ["deck", "d1", deck({ conflictAt: later })],
      ["slide", "sl1", slide("From the file", later)],
    ]);
    expect(t.texts("draft")).toEqual([]);
    expect(t.statuses).not.toContain(WON);
  });

  test("one the MC refuses is kept as well", async () => {
    const t = await opened({
      "space.slide.update": () => {
        throw new Error("slides/launch.md could not be written.");
      },
    });
    await retitle(t);
    expect(t.statuses.at(-1)).toBe("slides/launch.md could not be written.");
    expect(t.texts("draft")[0]).toEndWith("My title");
  });
});
