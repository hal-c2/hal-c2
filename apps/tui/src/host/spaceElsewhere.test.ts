import { describe, expect, test } from "bun:test";
import type { SpacePresenceViewer } from "@hal-c2/contracts";
import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";

import type { MachineOfKey } from "../connection.ts";
import type { AskSpec } from "./askState.ts";
import type { PickRequest } from "./composerState.ts";
import { memoryMutedThreads } from "./mutedThreads.ts";
import type { SpaceDraft } from "./spaceEdits.ts";
import type { SpaceClient } from "./spaceMachines.ts";
import {
  createSpaceController,
  type SpaceControllerOptions,
  type TuiSpaceState,
} from "./spaceState.ts";

// This machine and "desktop" have a project, a Space, a page and a block each, all of the same
// ids: what is on the other machine is told apart only by where it is.

const at = "2026-07-15T12:00:00.000Z";
const user = { type: "user" } as const;
const entity = (id: string, fields: Record<string, unknown>) => ({
  id,
  createdAt: at,
  updatedAt: at,
  ...fields,
});
const file = { projectId: "p1", path: "docs/guide.md", missing: false, conflictAt: null };
const guide = entity("g1", {
  spaceId: "ps1",
  title: "Guide",
  parentPageId: null,
  sourceThreadId: null,
  trashedAt: null,
  file,
});
const words = (text: string, revision = 1) =>
  entity("b1", {
    pageId: "g1",
    kind: "paragraph",
    text,
    revision,
    checked: false,
    linkedPageId: null,
    order: "a",
    createdBy: user,
    updatedBy: user,
  });
const snapshot = (
  offset: number,
  rows: ReadonlyArray<readonly [string, string, Record<string, unknown>]>,
): EntityStreamFrame => ({ type: "snapshot", part: 0, done: true, offset, rows });
const settle = async () => {
  for (let turn = 0; turn < 20; turn += 1) await Promise.resolve();
};

interface Call {
  readonly method: string;
  readonly payload: unknown;
}

/** One MC: its project's file, the page of it, and what was asked. */
function fakeMc(text: string) {
  const calls: Call[] = [];
  const mc = {
    calls,
    text,
    down: false,
    follows: [] as Array<{
      readonly stream: string;
      readonly frame: (frame: EntityStreamFrame) => void;
      readonly fail: (why: string) => void;
    }>,
    present: new Set<string>(),
    uploaded: [] as string[],
    answers: new Map<string, (payload: never) => unknown>([
      [
        "space.files.list",
        () => ({
          config: "default",
          files: [{ relativePath: file.path, kind: "page", page: null }],
          spaceId: "ps1",
        }),
      ],
      ["space.page.openFile", () => ({ spaceId: "ps1", page: guide, created: false })],
      ["space.page.agentTarget", () => ({ projectId: "p1" })],
      ["space.list", () => ({ spaces: [entity("s1", { name: "Notes" })] })],
    ]),
    sent: (method: string) =>
      calls.filter((call) => call.method === method).map((call) => call.payload),
    /** Sends the page to whoever follows its Space. */
    tell: (offset: number, revision = 1) => {
      const follow = mc.follows.findLast(({ stream }) => stream === "space:ps1")!;
      follow.frame(
        snapshot(offset, [
          ["page", "g1", guide],
          ["block", "b1", words(mc.text, revision)],
        ]),
      );
    },
    client: {
      mcCall: async (method: string, payload: unknown) => {
        if (mc.down) throw new Error("MC unavailable: noconnection");
        calls.push({ method, payload });
        const answer = mc.answers.get(method);
        if (!answer) throw new Error(`refused: ${method}`);
        return answer(payload as never);
      },
      subscribeMcStream: (
        stream: string,
        frame: (frame: EntityStreamFrame) => void,
        fail?: (why: string) => void,
      ) => {
        mc.follows.push({ stream, frame, fail: (why) => fail?.(why) });
        return () => {};
      },
      subscribeSpacePresence: (
        spaceId: string,
        pageId: string,
        _on: (viewers: ReadonlyArray<SpacePresenceViewer>) => void,
      ) => {
        mc.present.add(`${spaceId}/${pageId}`);
        return () => mc.present.delete(`${spaceId}/${pageId}`);
      },
      uploadToMc: async (url: string) => void mc.uploaded.push(url),
      getAttachmentImage: async () => null,
    } as unknown as SpaceClient,
  };
  return mc;
}

function setup(extra: Partial<SpaceControllerOptions> = {}) {
  const here = fakeMc("Here");
  const desktop = fakeMc("There");
  const link = { online: true, listed: true };
  const statuses: string[] = [];
  const asks: AskSpec[] = [];
  const menus: PickRequest[] = [];
  const shown: Array<readonly [string, string]> = [];
  const drafts = new Map<string, SpaceDraft>();
  let state: TuiSpaceState | null = null;
  const controller = createSpaceController({
    client: {
      ...here.client,
      machineOf: (key) =>
        (key.startsWith("env2:")
          ? {
              client: desktop.client,
              id: key.slice(5),
              machine: { id: "env2", label: "desktop", online: link.online },
            }
          : { client: here.client, id: key, machine: null }) as MachineOfKey,
    },
    readLocalBytes: async () => Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    height: () => 30,
    width: () => 80,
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
      ...(link.listed ? [{ id: "env2:p1", title: "shop" }] : []),
    ],
    openThread: () => {},
    showFile: (projectId, path) => shown.push([projectId, path]),
    machineId: () => "env1",
    origin: "http://laptop.lan:3780",
    drafts: {
      list: () => [...drafts.values()],
      save: (draft) => void drafts.set(draft.id, draft),
      remove: (id) => void drafts.delete(id),
    },
    ...extra,
  });
  const view = () => state!;
  const dispatch = (action: string, value: Record<string, unknown> = {}) =>
    controller.dispatch(action, value);
  const texts = (kind: string) =>
    view()
      .rows.filter((row) => row.kind === kind && row.first)
      .map((row) => row.text.slice(2).trim());
  /** Opens the project's guide and lets its machine tell it. */
  const openGuide = async (projectId: string) => {
    dispatch("space.openProjectFile", { projectId, path: file.path });
    await settle();
    (projectId === "p1" ? here : desktop).tell(1);
  };
  const type = (text: string) => {
    dispatch("space.select", { key: "block:b1" });
    dispatch("space.edit");
    asks.at(-1)!.onSubmit(text);
  };
  /** desktop's connection goes, or is back, as its stream and the list of machines say it. */
  const online = (now: boolean) => {
    desktop.down = !now;
    link.online = now;
    if (!now) desktop.follows.at(-1)!.fail("MC unavailable: noconnection");
    controller.threadsChanged();
  };
  return {
    here,
    desktop,
    link,
    statuses,
    asks,
    menus,
    shown,
    drafts,
    controller,
    view,
    dispatch,
    texts,
    openGuide,
    type,
    online,
  };
}

describe("a page of a project on another machine", () => {
  test("a section names its machine, and its files are asked of it", async () => {
    const t = setup();
    t.dispatch("space.open");
    t.here.follows[0]!.frame(snapshot(1, [["space", "s1", entity("s1", { name: "Research" })]]));
    await settle();
    t.dispatch("space.select", { key: "space:s1" });
    t.dispatch("space.activate");
    t.here.follows.at(-1)!.frame(snapshot(1, []));
    expect(t.texts("project")).toEqual(["▸ docs", "▸ shop · desktop"]);
    expect(t.desktop.sent("space.files.list")).toEqual([{ projectId: "p1" }]);
    expect(t.here.sent("space.files.list")).toEqual([{ projectId: "p1" }]);
  });

  test("reads, saves and who is on it are its machine's, though this one has the same ids", async () => {
    const t = setup();
    t.desktop.answers.set("space.block.update", () => ({ block: words("Mine", 2) }));
    await t.openGuide("env2:p1");
    expect(t.view().title).toBe("page · Guide · on desktop");
    expect(t.texts("block")).toEqual(["There"]);
    t.type("Mine");
    await settle();
    expect(t.desktop.sent("space.block.update")).toMatchObject([
      { spaceId: "ps1", blockId: "b1", text: "Mine", baseText: "There" },
    ]);
    expect([...t.desktop.present]).toEqual(["ps1/g1"]);
    expect(t.here.sent("space.block.update")).toEqual([]);
    expect([...t.here.present]).toEqual([]);
    // The page of this machine's own project of that id is another page.
    await t.openGuide("p1");
    expect(t.view().title).toBe("page · Guide");
    expect(t.texts("block")).toEqual(["Here"]);
    expect([...t.desktop.present]).toEqual([]);
  });

  test("a machine that goes away says so and keeps what is typed; back, it carries on", async () => {
    const t = setup();
    await t.openGuide("env2:p1");
    t.dispatch("space.select", { key: "block:b1" });
    t.dispatch("space.edit");
    t.online(false);
    expect(t.statuses.at(-1)).toBe(
      "desktop cannot be reached: the page stays as it was, and what you type is kept.",
    );
    expect(t.view().title).toBe("page · Guide · on desktop, out of reach");
    expect(t.texts("block")).toEqual(["There"]);
    t.asks.at(-1)!.onSubmit("Typed while away");
    await settle();
    expect(t.statuses.at(-1)).toStartWith("desktop cannot be reached.");
    expect(t.texts("draft")[0]).toEndWith("Typed while away");
    expect([...t.drafts.values()]).toMatchObject([{ machineId: "env2", spaceId: "ps1" }]);

    // Someone there changed the page meanwhile: the reader sees it, and the typed text stays.
    t.online(true);
    t.desktop.text = "Changed there";
    t.desktop.tell(9, 5);
    expect(t.statuses.at(-1)).toBe("desktop is back.");
    expect(t.view().title).toBe("page · Guide · on desktop");
    expect(t.texts("block")).toEqual(["Changed there"]);
    expect(t.texts("draft")[0]).toEndWith("Typed while away");

    // Saved from the words it began with, so that MC can tell the two changes apart.
    t.dispatch("space.select", { key: t.view().rows.find((row) => row.kind === "draft")!.key });
    t.dispatch("space.edit");
    t.asks.at(-1)!.onSubmit("Typed while away");
    await settle();
    expect(t.desktop.sent("space.block.update")).toMatchObject([
      { spaceId: "ps1", text: "Typed while away", baseText: "There" },
    ]);
    expect(t.here.sent("space.block.update")).toEqual([]);
  });

  test("what was typed on it is not offered on this machine's page of the same ids", async () => {
    const t = setup();
    await t.openGuide("env2:p1");
    t.online(false);
    t.type("For desktop");
    await settle();
    await t.openGuide("p1");
    expect(t.texts("draft")).toEqual([]);
    t.online(true);
    await t.openGuide("env2:p1");
    expect(t.texts("draft")[0]).toEndWith("For desktop");
  });

  test("a page of a machine that never answered says why, and Esc leaves it", async () => {
    const t = setup();
    t.dispatch("space.openProjectFile", { projectId: "env2:p1", path: file.path });
    await settle();
    t.online(false);
    expect(t.view()).toMatchObject({ status: "error", message: "desktop cannot be reached." });
    t.dispatch("space.back");
    expect(t.view().view).toBe("spaces");
  });

  test("an agent is asked there, in one of that machine's projects", async () => {
    const t = setup();
    t.desktop.answers.set("space.page.askAgent", () => ({ threadId: "t9" }));
    await t.openGuide("env2:p1");
    t.dispatch("space.prompt");
    await settle();
    const prompt = t.controller.prompt()!;
    expect(prompt.projects().map((project) => project.id)).toEqual(["env2:p1"]);
    await prompt.submit({
      text: "@agent tidy this",
      attachments: [],
      projectId: "env2:p1",
      modelSelection: null,
      runtimeMode: "full-access",
      interactionMode: "default",
    });
    expect(t.desktop.sent("space.page.askAgent")).toMatchObject([
      { spaceId: "ps1", pageId: "g1", request: "tidy this", projectId: "p1" },
    ]);
    expect(t.here.sent("space.page.askAgent")).toEqual([]);
  });

  test("an image is uploaded to its machine", async () => {
    const t = setup();
    t.desktop.answers.set("attachments.createUploadUrl", () => ({
      attachmentId: "a1",
      relativeUrl: "/up/a1",
    }));
    t.desktop.answers.set("space.image.add", () => ({ image: { id: "i1" } }));
    await t.openGuide("env2:p1");
    t.dispatch("space.images");
    t.dispatch("space.import");
    t.asks.at(-1)!.onSubmit("/home/me/cat.png");
    await t.controller.settled();
    expect(t.desktop.uploaded).toEqual(["/up/a1"]);
    expect(t.desktop.sent("space.image.add")).toMatchObject([{ spaceId: "ps1" }]);
    expect(t.here.uploaded).toEqual([]);
  });

  test("it is copied into a Space of its machine, and not into this one's", async () => {
    const t = setup();
    t.desktop.answers.set("space.page.copy", () => ({ page: entity("c1", { title: "Guide" }) }));
    await t.openGuide("env2:p1");
    t.dispatch("space.copyPage");
    await settle();
    const menu = t.menus.at(-1)!;
    expect(menu.options.map((option) => option.label)).toEqual(["Notes · desktop"]);
    menu.onChoose(menu.options[0]!.value as never);
    await settle();
    expect(t.desktop.sent("space.page.copy")).toEqual([
      { spaceId: "ps1", pageId: "g1", toSpaceId: "s1" },
    ]);
    expect(t.here.sent("space.page.copy")).toEqual([]);
  });

  test("its site is not given this machine's address, and its file opens in its own project", async () => {
    const t = setup();
    t.desktop.answers.set("space.page.publish", () => ({ site: { url: "http://desktop/x" } }));
    await t.openGuide("env2:p1");
    t.dispatch("space.publish");
    await settle();
    expect(t.desktop.sent("space.page.publish")).toEqual([{ spaceId: "ps1", pageId: "g1" }]);
    t.dispatch("space.files");
    expect(t.shown).toEqual([["env2:p1", "docs/guide.md"]]);
  });

  test("its section stays open over a time it is not listed, and its files are asked again", async () => {
    const sections = memoryMutedThreads();
    const t = setup({ projectSections: sections });
    t.dispatch("space.open");
    t.here.follows[0]!.frame(snapshot(1, [["space", "s1", entity("s1", { name: "Research" })]]));
    await settle();
    t.dispatch("space.select", { key: "space:s1" });
    t.dispatch("space.activate");
    t.here.follows.at(-1)!.frame(snapshot(1, []));
    const toggle = (key: string) => {
      t.dispatch("space.select", { key });
      t.dispatch("space.activate");
    };
    toggle("project:env2:p1");
    t.link.listed = false;
    t.link.online = false;
    t.controller.threadsChanged();
    toggle("project:p1");
    t.link.listed = true;
    t.link.online = true;
    t.controller.threadsChanged();
    await settle();
    toggle("project:p1");
    expect(t.texts("project")).toEqual(["▸ docs", "▾ shop · desktop"]);
    expect(t.desktop.sent("space.files.list").length).toBeGreaterThan(1);
  });

  test("the sections of a machine taken out of the cluster are forgotten, one out of reach keeps its own", () => {
    const kept = ["p1", "p1|docs", "env3:p1", "env3:p1|docs"];
    const sections = memoryMutedThreads([...kept, "env2:p1", "env2:p1|docs"]);
    const t = setup({ projectSections: sections });
    t.link.listed = false;
    t.link.online = false;
    t.controller.threadsChanged();
    expect(sections.load()).toHaveLength(6);
    // With the pane shut, as it is while the user removes a machine.
    t.controller.machineRemoved("env2");
    expect(sections.load()).toEqual(kept);
    t.controller.machineRemoved("");
    expect(sections.load()).toEqual(kept);
  });
});
