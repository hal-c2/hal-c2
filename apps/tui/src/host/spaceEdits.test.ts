import { describe, expect, test } from "bun:test";
import type { SpaceBlock } from "@hal-c2/contracts";

import { createSpaceEdits, type SpaceTyped } from "./spaceEdits.ts";

const block = (fields: Partial<SpaceBlock> = {}) =>
  ({
    id: "b1",
    pageId: "p1",
    kind: "bullet",
    text: "Ship",
    revision: 1,
    depth: 0,
    ...fields,
  }) as SpaceBlock;

/** Edits against a block the test stores, whose saves it lets land or fails one by one. */
function setup() {
  const stored = new Map<string, SpaceBlock>([["b1", block()]]);
  const sent: Array<{
    input: Record<string, unknown>;
    land: () => SpaceBlock;
    fail: (why: string) => void;
  }> = [];
  const said: string[] = [];
  const edits = createSpaceEdits({
    call: (_method, payload) => {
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
    spaceId: () => "s1",
    refused: (why) => said.push(why),
    reason: (error) => (error as Error).message,
    changed: () => {},
  });
  const deeper = () =>
    edits.change(block(), (now) => ({ method: "update", input: { depth: (now.depth ?? 0) + 1 } }));
  const typed = (text: string, fields: Partial<SpaceTyped> = {}): SpaceTyped => ({
    spaceId: "s1",
    pageId: "p1",
    blockId: "b1",
    text,
    again: () => {},
    ...fields,
  });
  const write = (draft: SpaceTyped) =>
    edits.change(block(), () => ({ method: "update", input: { text: draft.text } }), draft);
  const kept = () => edits.drafts("s1").map((draft) => draft.text);
  return { edits, stored, sent, said, deeper, typed, write, kept };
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
    expect(edits.drafts("s2")).toEqual([]);
    expect(kept()).toEqual(["Mine"]);
    edits.drop(edits.drafts("s1")[0]!.id);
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
    const { sent, typed, write, kept } = setup();
    const draft = typed("Mine");
    write(draft);
    sent[0]!.fail("refused");
    await settle();
    write({ ...draft, text: "Mine, longer" });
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
