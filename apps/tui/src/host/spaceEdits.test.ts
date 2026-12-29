import { describe, expect, test } from "bun:test";
import type { SpaceBlock, SpaceComment, SpaceSlide } from "@hal-c2/contracts";

import { MAX_SPACE_DRAFTS, type SpaceDraftStore } from "./spaceDraftStore.ts";
import {
  createSpaceEdits,
  type SpaceDraft,
  type SpaceSaving,
  type SpaceTyped,
} from "./spaceEdits.ts";

const block = (fields: Partial<Omit<SpaceBlock, "id">> & { readonly id?: string } = {}) =>
  ({
    id: "b1",
    pageId: "p1",
    kind: "bullet",
    text: "Ship",
    revision: 1,
    depth: 0,
    ...fields,
  }) as SpaceBlock;

/** This device's drafts, as every client of it has them. */
function device() {
  const files = new Map<string, SpaceDraft>();
  const disk = { full: false };
  const store: SpaceDraftStore = {
    list: () => [...files.values()].toSorted((a, b) => (a.id < b.id ? -1 : 1)),
    save: (draft) => {
      if (disk.full) throw new Error("no space left");
      files.set(draft.id, draft);
    },
    remove: (id) => void files.delete(id),
  };
  return { store, disk };
}

/** Edits against a block the test stores, whose saves it lets land or fails one by one. */
function setup(store?: SpaceDraftStore) {
  const stored = new Map<string, SpaceBlock>([["b1", block()]]);
  const sent: Array<{
    input: Record<string, unknown>;
    land: () => SpaceBlock;
    fail: (why: string) => void;
  }> = [];
  const said: string[] = [];
  // What the page has, as far as this client knows, and the adds sent to it.
  const page = { things: [] as Array<SpaceBlock | SpaceSlide | SpaceComment> | undefined };
  const adds: Array<{ land: () => void; fail: (why: string) => void }> = [];
  const edits = createSpaceEdits({
    call: (_machine, _method, payload) => {
      const input = payload as Record<string, unknown>;
      const reply = Promise.withResolvers<{ block: SpaceBlock }>();
      sent.push({
        input,
        land: () => {
          const was = stored.get("b1") ?? block();
          const { spaceId: _space, blockId: _block, ...fields } = input;
          const next = { ...was, ...fields, revision: (was.revision ?? 0) + 1 } as SpaceBlock;
          reply.resolve({ block: next });
          return next;
        },
        fail: (why) => reply.reject(new Error(why)),
      });
      return reply.promise;
    },
    stored: (id) => stored.get(id),
    things: () => page.things,
    space: () => ({ machineId: "m1", spaceId: "s1" }),
    store,
    nowMs: () => 1_000,
    refused: (why) => said.push(why),
    reason: (error) => (error as Error).message,
    changed: () => {},
  });
  edits.reload();
  const deeper = () =>
    edits.change(block(), (now) => ({ method: "update", input: { depth: (now.depth ?? 0) + 1 } }));
  const typed = (text: string, fields: Partial<SpaceTyped> = {}): SpaceTyped => ({
    machineId: "m1",
    spaceId: "s1",
    pageId: "p1",
    blockId: "b1",
    field: { type: "text", kind: "bullet", baseRevision: 1, baseText: "Ship" },
    text,
    ...fields,
  });
  const write = (draft: SpaceTyped) => edits.save(draft, block());
  const add = (draft: SpaceSaving) =>
    edits.add(draft, () => {
      const reply = Promise.withResolvers<void>();
      adds.push({ land: reply.resolve, fail: (why) => reply.reject(new Error(why)) });
      return reply.promise;
    });
  const drafts = () => edits.drafts("m1", "s1");
  const kept = () => drafts().map((draft) => draft.text);
  return { edits, stored, sent, said, page, adds, deeper, typed, write, add, drafts, kept };
}
const settle = async () => {
  for (let turn = 0; turn < 10; turn += 1) await Promise.resolve();
};

describe("changes to a block", () => {
  test("go one behind the other, each made from what the one before stored", async () => {
    const { sent, deeper, stored } = setup();
    deeper();
    deeper();
    expect(sent).toHaveLength(1);
    // The reply is here before the stream is.
    const first = sent[0]!.land();
    await settle();
    expect(sent.map((save) => save.input.depth)).toEqual([1, 2]);
    stored.set("b1", first);
  });

  test("are made from someone else's change that came while one was on its way", async () => {
    const { sent, deeper, stored } = setup();
    deeper();
    deeper();
    sent[0]!.land();
    stored.set("b1", block({ depth: 4, revision: 9 }));
    await settle();
    expect(sent[1]!.input.depth).toBe(5);
  });

  test("in two Spaces whose blocks share an id wait for and build on their own", async () => {
    const { edits, sent, stored } = setup();
    const deeper = (spaceId: string, depth: number) =>
      edits.change(
        block({ depth }),
        (now) => ({ method: "update", input: { depth: (now.depth ?? 0) + 1 } }),
        { machineId: "m1", spaceId },
      );
    stored.clear();
    deeper("s1", 0);
    deeper("env2:s1", 4);
    // Neither waits for the other.
    expect(sent.map(({ input }) => [input.spaceId, input.depth])).toEqual([
      ["s1", 1],
      ["env2:s1", 5],
    ]);
    sent[0]!.land();
    await settle();
    deeper("env2:s1", 4);
    sent[1]!.fail("refused");
    await settle();
    expect(sent[2]!.input).toMatchObject({ spaceId: "env2:s1", depth: 5 });
  });

  test("a refused one does not hold up the next", async () => {
    const { sent, deeper, said } = setup();
    deeper();
    deeper();
    sent[0]!.fail("The connection to the MC was lost.");
    await settle();
    expect(sent[1]!.input.depth).toBe(1);
    expect(said).toEqual(["The connection to the MC was lost."]);
  });

  // Every order in which two saves can end, with the reader leaving the Space between or not.
  for (const first of ["lands", "fails"] as const) {
    for (const second of ["lands", "fails"] as const) {
      for (const gone of [false, true]) {
        test(`the first ${first}, the second ${second}${gone ? ", the Space left between" : ""}: nothing typed is lost`, async () => {
          const { sent, stored, typed, write, kept, said } = setup();
          write(typed("One"));
          write(typed("Two"));
          const end = async (index: number, how: "lands" | "fails") => {
            if (how === "fails") sent[index]!.fail("refused");
            else {
              const next = sent[index]!.land();
              if (!gone) stored.set("b1", next);
            }
            await settle();
          };
          await end(0, first);
          if (gone) stored.clear();
          await end(1, second);
          expect(sent.map((save) => save.input.text)).toEqual(["One", "Two"]);
          const failed = [
            ...(first === "fails" ? ["One"] : []),
            ...(second === "fails" ? ["Two"] : []),
          ];
          expect(kept()).toEqual(failed);
          expect(said).toHaveLength(failed.length);
        });
      }
    }
  }
});

describe("typed text the MC refused", () => {
  test("is kept for its own Space until dropped", async () => {
    const { edits, sent, typed, write, kept } = setup();
    write(typed("Mine"));
    sent[0]!.fail("refused");
    await settle();
    expect(edits.drafts("m1", "s2")).toEqual([]);
    expect(edits.drafts("m2", "s1")).toEqual([]);
    expect(kept()).toEqual(["Mine"]);
    edits.drop(edits.drafts("m1", "s1")[0]!.id);
    expect(kept()).toEqual([]);
  });

  test("outlives the block it was typed for", async () => {
    const { sent, stored, typed, write, kept } = setup();
    write(typed("Mine"));
    stored.clear();
    sent[0]!.fail("This block was deleted.");
    await settle();
    expect(kept()).toEqual(["Mine"]);
  });

  test("is not kept twice when it is tried again", async () => {
    const { sent, typed, write, drafts, kept } = setup();
    write(typed("Mine"));
    sent[0]!.fail("refused");
    await settle();
    write({ ...drafts()[0]!, text: "Mine, longer" });
    expect(kept()).toEqual([]);
    sent[1]!.fail("refused");
    await settle();
    expect(kept()).toEqual(["Mine, longer"]);
  });

  test("goes once the page has it: a save whose answer was lost, or a conflict's words", async () => {
    const { sent, stored, typed, write, kept } = setup();
    write(typed("Mine"));
    sent[0]!.fail("The connection to the MC was lost.");
    await settle();
    expect(kept()).toEqual(["Mine"]);
    stored.set("b1", block({ text: "Mine", revision: 2 }));
    expect(kept()).toEqual([]);

    write(typed("Yours"));
    sent[1]!.fail("conflict");
    await settle();
    stored.set("b1", block({ conflict: { text: "Yours" } } as unknown as Partial<SpaceBlock>));
    expect(kept()).toEqual([]);
  });
});

const LOST = "The connection to the MC was lost.";
const slide = (id: string, title: string, body = "") =>
  ({ id, deckId: "p1", title, body }) as SpaceSlide;

// What each way of adding text makes, and things close to it that it does not.
const ADDS: ReadonlyArray<{
  name: string;
  field: SpaceTyped["field"];
  made: (id: string) => SpaceBlock | SpaceSlide | SpaceComment;
  others: ReadonlyArray<SpaceBlock | SpaceSlide | SpaceComment>;
}> = [
  {
    name: "a new block",
    field: { type: "block", kind: "bullet", depth: 0 },
    made: (id) => block({ id, text: "Mine" }),
    others: [
      block({ id: "o1", text: "Mine", kind: "paragraph" }),
      block({ id: "o2", text: "Mine " }),
      { id: "o3", body: "Mine" } as SpaceComment,
    ],
  },
  {
    name: "the words of a block that is gone",
    field: { type: "text", kind: "code", baseRevision: 1, baseText: "Ship" },
    made: (id) => block({ id, text: "Mine", kind: "code" }),
    others: [block({ id: "o1", text: "Mine" })],
  },
  {
    name: "a new slide",
    field: { type: "slide", part: "title" },
    made: (id) => slide(id, "Mine"),
    others: [slide("o1", "", "Mine"), slide("o2", "Mine", "More")],
  },
  {
    name: "the body of a slide that is gone",
    field: { type: "body", was: "Hello" },
    made: (id) => slide(id, "", "Mine"),
    others: [slide("o1", "Mine"), slide("o2", "Plan", "Mine")],
  },
  {
    name: "a comment",
    field: { type: "comment" },
    made: (id) => ({ id, body: "Mine", blockId: null }) as SpaceComment,
    others: [
      block({ id: "o1", text: "Mine" }),
      { id: "o2", body: "Mine too", blockId: null } as SpaceComment,
      { id: "o3", body: "Mine", blockId: "b2" } as SpaceComment,
    ],
  },
];

for (const { name, field, made, others } of ADDS) {
  describe(`${name}, whose answer was lost`, () => {
    const lost = async (store?: SpaceDraftStore, there: ReturnType<typeof made>[] = []) => {
      const t = setup(store);
      t.page.things = there;
      t.add(t.typed("Mine", { blockId: null, field }));
      t.adds[0]!.fail(LOST);
      await settle();
      return t;
    };

    test("is offered until it shows up on the page", async () => {
      const t = await lost();
      expect(t.kept()).toEqual(["Mine"]);
      t.page.things = [...others];
      expect(t.kept()).toEqual(["Mine"]);
      t.page.things = [...others, made("new")];
      expect(t.kept()).toEqual([]);
    });

    test("goes too when it shows up for the next client", async () => {
      const { store } = device();
      await lost(store);
      const next = setup(store);
      // The page is not read yet.
      next.page.things = undefined;
      expect(next.kept()).toEqual(["Mine"]);
      next.page.things = [made("new")];
      expect(next.kept()).toEqual([]);
      expect(store.list()).toEqual([]);
    });

    test("goes when the client closed before any answer", async () => {
      const { store } = device();
      const t = setup(store);
      t.add(t.typed("Mine", { blockId: null, field }));
      const next = setup(store);
      next.page.things = [made("new")];
      expect(next.kept()).toEqual([]);
    });

    test("is not taken for one that was there before", async () => {
      const { store } = device();
      const t = await lost(store, [made("old")]);
      expect(t.kept()).toEqual(["Mine"]);
      const next = setup(store);
      next.page.things = [made("old")];
      expect(next.kept()).toEqual(["Mine"]);
      next.page.things = [made("old"), made("new")];
      expect(next.kept()).toEqual([]);
    });

    test("is not added again when it shows up while it is open", async () => {
      const t = await lost();
      const [draft] = t.drafts();
      t.page.things = [made("new")];
      t.add(draft!);
      expect(t.adds).toHaveLength(1);
      expect(t.kept()).toEqual([]);
    });

    test("tried again, is still told by what was there the first time", async () => {
      const t = await lost();
      const [draft] = t.drafts();
      // The reader left the Space with the prompt open; the first one shows up on coming back.
      t.page.things = undefined;
      t.add(draft!);
      t.page.things = [made("new")];
      t.adds[1]!.fail(LOST);
      await settle();
      expect(t.kept()).toEqual([]);
    });

    test("tried again with other words, is told by what is there then", async () => {
      const t = setup();
      t.add(t.typed("Yours", { blockId: null, field }));
      t.adds[0]!.fail(LOST);
      await settle();
      t.page.things = [made("theirs")];
      t.add({ ...t.drafts()[0]!, text: "Mine" });
      t.adds[1]!.fail(LOST);
      await settle();
      expect(t.kept()).toEqual(["Mine"]);
      t.page.things = [made("theirs"), made("new")];
      expect(t.kept()).toEqual([]);
    });
  });
}

describe("text added", () => {
  const field = { type: "block", kind: "bullet", depth: 0 } as const;

  test("that the MC refused stays offered", async () => {
    const { store } = device();
    const t = setup(store);
    t.page.things = [block()];
    t.add(t.typed("Mine", { field }));
    t.adds[0]!.fail("refused");
    await settle();
    expect(t.kept()).toEqual(["Mine"]);
    expect(t.said).toEqual(["refused"]);
    const next = setup(store);
    next.page.things = [block()];
    expect(next.kept()).toEqual(["Mine"]);
  });

  test("on a page this client can't see is offered, whatever turns up there", async () => {
    const t = setup();
    t.page.things = undefined;
    t.add(t.typed("Mine", { field }));
    t.adds[0]!.fail(LOST);
    await settle();
    t.page.things = [block({ id: "new", text: "Mine" })];
    expect(t.kept()).toEqual(["Mine"]);
  });
});

describe("typed text on this device's disk", () => {
  test("is there for the next client from the moment it is sent, until it lands", async () => {
    const { store } = device();
    const first = setup(store);
    first.write(first.typed("Mine"));
    // The client closes with the answer still out.
    expect(setup(store).kept()).toEqual(["Mine"]);
    first.sent[0]!.land();
    await settle();
    expect(setup(store).kept()).toEqual([]);
  });

  test("a refused save is offered after a restart, saves from the words it began with, and goes", async () => {
    const { store } = device();
    const first = setup(store);
    first.write(first.typed("Mine"));
    first.sent[0]!.fail("refused");
    await settle();
    const next = setup(store);
    next.write({ ...next.drafts()[0]!, text: "Mine again" });
    expect(next.sent[0]!.input).toMatchObject({
      text: "Mine again",
      baseRevision: 1,
      baseText: "Ship",
    });
    next.sent[0]!.land();
    await settle();
    expect(store.list()).toEqual([]);
    // The client still open sees that when it reads the disk again.
    first.edits.reload();
    expect(first.kept()).toEqual([]);
  });

  test("the oldest makes room, and the user is told", async () => {
    const { store } = device();
    const t = setup(store);
    for (let index = 0; index <= MAX_SPACE_DRAFTS; index += 1) {
      t.write(t.typed(`Text ${index}`));
      t.sent[index]!.fail("refused");
      await settle();
    }
    expect(t.kept()).toHaveLength(MAX_SPACE_DRAFTS);
    expect(t.kept()[0]).toBe("Text 1");
    expect(store.list().map((draft) => draft.text)).toEqual(t.kept());
    expect(t.said.at(-1)).toContain("oldest unsaved text was discarded");
  });

  test("a disk that refuses leaves the draft in this client, and says so", async () => {
    const { store, disk } = device();
    disk.full = true;
    const t = setup(store);
    t.write(t.typed("Mine"));
    t.sent[0]!.fail("refused.");
    await settle();
    expect(t.kept()).toEqual(["Mine"]);
    expect(t.said).toEqual(["refused. It is kept only until this client closes: no space left"]);
  });
});
