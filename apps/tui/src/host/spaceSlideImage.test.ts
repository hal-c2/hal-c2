import { describe, expect, test } from "bun:test";
import type { SpaceImage, SpaceSlide } from "@hal-c2/contracts";

import { createSpaceSlideImages } from "./spaceSlideImage.ts";

const image = (id: string, trashedAt: string | null = null) =>
  ({ id, name: `${id}.png`, trashedAt }) as unknown as SpaceImage;
const slide = (imageId?: string | null) =>
  ({ id: "a", deckId: "d1", imageId }) as unknown as SpaceSlide;

/** `now` is the slide as the stream has it when the menu is answered. */
function setup(images: SpaceImage[]) {
  const calls: Array<[string, unknown]> = [];
  const statuses: string[] = [];
  const seen: Array<string | undefined> = [];
  const held = { now: undefined as SpaceSlide | undefined, spaceId: "s1" };
  let menu: { title: string; options: Array<{ label: string; value: string }> } | null = null;
  let answer: (value: string) => void = () => {};
  const slides = createSpaceSlideImages({
    images: () => images,
    show: (shown) => seen.push(shown?.name),
    now: () => held.now,
    spaceId: () => held.spaceId,
    send: async (method, payload) => calls.push([method, payload]),
    status: (text) => statuses.push(text),
    menu: ({ onChoose, ...spec }) => {
      menu = spec;
      answer = onChoose;
    },
  });
  const open = (on: SpaceSlide) => {
    held.now = on;
    slides.choose(on);
  };
  const labels = () => menu?.options.map(({ label }) => label) ?? null;
  const pick = (label: string) => answer(menu!.options.find((o) => o.label === label)!.value);
  return { slides, open, labels, pick, held, calls, statuses, seen };
}

const change = (imageId: string | null) => [
  "space.slide.update",
  { spaceId: "s1", slideId: "a", imageId },
];

describe("a slide's image", () => {
  test("is said in words, also once it is in the trash or gone", () => {
    const { slides } = setup([image("fox"), image("old", "2026-07-15T12:00:00.000Z")]);
    expect([undefined, null, "fox", "old", "lost"].map((id) => slides.text(slide(id)))).toEqual([
      null,
      null,
      "[image: fox.png]",
      "[image: old.png is in the trash]",
      "[image: it was deleted]",
    ]);
  });

  test("is picked, replaced, seen and taken off", () => {
    const t = setup([image("fox"), image("cat"), image("old", "2026-07-15T12:00:00.000Z")]);
    t.open(slide());
    expect(t.labels()).toEqual(["fox.png", "cat.png", "old.png (in the trash)"]);
    t.pick("fox.png");
    t.open(slide("fox"));
    expect(t.labels()).toEqual([
      "See it",
      "Take it off the slide",
      "cat.png",
      "old.png (in the trash)",
    ]);
    t.pick("See it");
    t.pick("cat.png");
    t.pick("Take it off the slide");
    expect(t.calls).toEqual([change("fox"), change("cat"), change(null)] as never);
    expect(t.seen).toEqual(["fox.png"]);
  });

  test("one that was deleted can still be taken off, with no image left to pick", () => {
    const t = setup([]);
    t.open(slide());
    expect(t.labels()).toBeNull();
    expect(t.statuses.at(-1)).toContain("no images yet");
    t.open(slide("lost"));
    t.pick("Take it off the slide");
    expect(t.calls).toEqual([change(null)] as never);
  });

  test("another client changed or deleted meanwhile is left alone, and the user is told", () => {
    const t = setup([image("fox"), image("cat")]);
    t.open(slide("fox"));
    t.held.now = slide("cat");
    t.pick("Take it off the slide");
    expect(t.statuses.at(-1)).toContain("changed meanwhile");
    t.held.now = undefined;
    t.pick("cat.png");
    expect(t.statuses.at(-1)).toContain("deleted meanwhile");
    expect(t.calls).toEqual([]);
  });
});
