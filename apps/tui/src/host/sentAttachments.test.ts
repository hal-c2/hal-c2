import { expect, it } from "bun:test";

import { placeSent, sendingAttachments } from "./sentAttachments.ts";

const sent = (name: string, mimeType: string, type = "file") => ({
  id: name,
  name,
  type,
  mimeType,
  sizeBytes: 1,
});

it("gives every attachment one place, with words and without", () => {
  const all = [
    sent("cart.png", "image/png", "image"),
    sent("demo.mp4", "video/mp4"),
    sent("one.m4a", "audio/mp4"),
    sent("two.m4a", "audio/mp4"),
    sent("report.pdf", "application/pdf"),
  ];
  const places = (words: boolean, files = all) =>
    Object.fromEntries(
      Object.entries(placeSent(files, words)).map(([place, ones]) => [
        place,
        ones.map(({ name }) => name),
      ]),
    );
  expect(places(true)).toEqual({
    above: ["cart.png", "demo.mp4"],
    inside: ["one.m4a", "two.m4a", "report.pdf"],
    alone: [],
    voices: [],
  });
  expect(places(false)).toEqual({
    above: [],
    inside: [],
    alone: ["cart.png", "demo.mp4", "report.pdf"],
    voices: ["one.m4a", "two.m4a"],
  });
  expect(places(false, all.slice(2, 4))).toMatchObject({
    inside: ["one.m4a"],
    voices: ["two.m4a"],
  });
  // One of a kind a newer MC sends still shows, in the bubble with the rest.
  const newer = [...all, sent("scene.usdz", "model/vnd.usdz+zip", "model")];
  expect(places(false, newer)).toMatchObject({ inside: newer.map(({ name }) => name), alone: [] });
});

it("tells the images of two messages on their way apart", () => {
  const upload = { type: "image", name: "a.png", mimeType: "image/png", sizeBytes: 1, dataUrl: "" };
  const image = { relativePath: "a.png", upload, preview: null } as const;
  const content = { text: "", images: [image, image] } as never;
  const ids = ["m-1", "m-2"].flatMap((id) => sendingAttachments(id, content).map((one) => one.id));
  expect(new Set(ids).size).toBe(4);
});
