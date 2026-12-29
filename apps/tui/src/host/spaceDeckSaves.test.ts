import { expect, test } from "bun:test";
import type { SpaceDeck, SpaceSlide } from "@hal-c2/contracts";

import { createSpaceDeckSaves, type DeckNow } from "./spaceDeckSaves.ts";

const BEFORE = "2026-07-15T12:00:00.000Z";
const SENT = "2026-07-15T12:00:01.000Z";
const LATER = "2026-07-15T12:00:02.000Z";

const slide = (title: string, updatedAt: string) =>
  ({ id: "a", deckId: "d", title, body: "", updatedAt }) as unknown as SpaceSlide;
const deckAt = (conflictAt: string | null, slides: ReadonlyArray<SpaceSlide>): DeckNow => ({
  deck: { id: "d", file: { conflictAt } } as unknown as SpaceDeck,
  slide: (id) => slides.find((each) => each.id === id),
});
const settle = async () => {
  for (let turn = 0; turn < 10; turn += 1) await Promise.resolve();
};

/** What the stream shows once the edit is through, by what became of it, and what is said then. */
const OUTCOMES = {
  landed: { at: deckAt(null, [slide("Mine", SENT)]), kept: false },
  "merged with the file": { at: deckAt(null, [slide("Mine, theirs", LATER)]), kept: false },
  "won over by the file": { at: deckAt(LATER, [slide("Theirs", LATER)]), kept: true },
  "won over by a file without the slide": { at: deckAt(LATER, []), kept: true },
} as const;

type Step = "reply" | "stream" | "leaves" | "returns";
/** Every order of the reply and the stream, with another Space open for a while in it or not. */
const ORDERS: ReadonlyArray<ReadonlyArray<Step>> = [
  ["reply", "stream"],
  ["stream", "reply"],
  ["leaves", "reply", "stream", "returns"],
  ["leaves", "stream", "reply", "returns"],
  ["leaves", "stream", "returns", "reply"],
  ["leaves", "returns", "stream", "reply"],
  ["leaves", "returns", "reply", "stream"],
  ["reply", "leaves", "stream", "returns"],
  ["stream", "leaves", "reply", "returns"],
];

for (const [name, { at, kept }] of Object.entries(OUTCOMES)) {
  for (const order of ORDERS) {
    test(`an edit ${name} is ${kept ? "kept" : "done with"}: ${order.join(", ")}`, async () => {
      let now = deckAt(null, [slide("Old", BEFORE)]);
      let away = false;
      const reply = Promise.withResolvers<{ readonly slide: SpaceSlide }>();
      const saves = createSpaceDeckSaves(() => (away ? null : now));
      const came: string[] = [];
      saves
        .save("s", "d", () => reply.promise)
        .then(
          () => came.push("saved"),
          (error: Error) => came.push(error.message),
        );
      for (const step of order) {
        expect(came).toEqual([]);
        if (step === "reply") reply.resolve({ slide: slide("Mine", SENT) });
        else if (step === "stream") now = at;
        else away = step === "leaves";
        saves.changed();
        await settle();
      }
      expect(came).toHaveLength(1);
      if (kept) expect(came[0]).toContain("The file changed under your edit");
      else expect(came).toEqual(["saved"]);
    });
  }
}

test("a conflict from before the edit is not the edit's", async () => {
  let now = deckAt(BEFORE, [slide("Old", BEFORE)]);
  const saves = createSpaceDeckSaves(() => now);
  const saved = saves.save("s", "d", async () => ({ slide: slide("Mine", SENT) }));
  now = deckAt(BEFORE, [slide("Mine", SENT)]);
  saves.changed();
  expect((await saved).slide.title).toBe("Mine");
});

test("a new slide is waited for, and one the file won over is kept", async () => {
  for (const wins of [false, true]) {
    let now = deckAt(null, []);
    const saves = createSpaceDeckSaves(() => now);
    const came: string[] = [];
    saves
      .save("s", "d", async () => ({ slide: slide("Mine", SENT) }))
      .then(
        () => came.push("saved"),
        () => came.push("kept"),
      );
    await settle();
    expect(came).toEqual([]);
    now = wins ? deckAt(LATER, []) : deckAt(null, [slide("Mine", SENT)]);
    saves.changed();
    await settle();
    expect(came).toEqual([wins ? "kept" : "saved"]);
  }
});

test("an ordinary deck's edit is done once the MC answers", async () => {
  const saves = createSpaceDeckSaves(() => ({
    deck: { id: "d" } as unknown as SpaceDeck,
    slide: () => undefined,
  }));
  const saved = await saves.save("s", "d", async () => ({ slide: slide("Mine", SENT) }));
  expect(saved.slide.title).toBe("Mine");
});

test("a refusal is the MC's own", async () => {
  const saves = createSpaceDeckSaves(() => deckAt(null, [slide("Old", BEFORE)]));
  const saved = saves.save("s", "d", () => Promise.reject(new Error("It is read-only.")));
  expect(saved).rejects.toThrow("It is read-only.");
});
