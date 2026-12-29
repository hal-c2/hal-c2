import { describe, expect, it } from "bun:test";

import {
  ATTACHMENT_LINK_TTL_MS,
  createAttachmentPreviews,
  MOST_ADDRESSES_ASKED,
} from "./attachmentPreviews.ts";

describe("createAttachmentPreviews", () => {
  it("keeps a ready link when its refresh fails, and tries again shortly", async () => {
    let now = 0;
    const answers: Array<string | Error> = [
      "https://mc/a?v=1",
      new Error("offline"),
      "https://mc/a?v=2",
    ];
    const previews = createAttachmentPreviews({
      client: {
        getAttachmentUrl: async () => {
          const answer = answers.shift()!;
          if (answer instanceof Error) throw answer;
          return answer;
        },
        getAttachmentImage: async () => null,
      } as never,
      inlineImages: false,
      nowMs: () => now,
      onChange: () => {},
    });

    previews.get("a", "file");
    await previews.settled();
    expect(previews.get("a", "file").link).toEqual({ state: "ready", url: "https://mc/a?v=1" });

    now += ATTACHMENT_LINK_TTL_MS;
    previews.get("a", "file");
    await previews.settled();
    expect(previews.get("a", "file").link).toEqual({ state: "ready", url: "https://mc/a?v=1" });
    // Not asked again on every redraw.
    expect(answers).toHaveLength(1);

    now += 60_000;
    previews.get("a", "file");
    await previews.settled();
    expect(previews.get("a", "file").link).toEqual({ state: "ready", url: "https://mc/a?v=2" });
  });

  it("asks for a few addresses at once, the last wanted first, and drops those of a thread left", async () => {
    const asked: Array<{ id: string; answer: (url: string | null) => void }> = [];
    const previews = createAttachmentPreviews({
      client: {
        getAttachmentUrl: (id: string) =>
          new Promise<string | null>((answer) => asked.push({ id, answer })),
        getAttachmentImage: async () => null,
      } as never,
      inlineImages: false,
      nowMs: () => 0,
      onChange: () => {},
    });
    const ids = () => asked.map(({ id }) => id);
    const tick = () => new Promise((resolve) => setImmediate(resolve));
    for (let at = 0; at < 10; at += 1) previews.get(`a${at}`);
    await tick();
    expect(ids()).toEqual(["a9", "a8", "a7", "a6", "a5", "a4"]);
    expect(asked).toHaveLength(MOST_ADDRESSES_ASKED);
    // One that fails gives its turn away as well.
    asked[0]!.answer("https://mc/a9");
    asked[1]!.answer(null);
    await tick();
    expect(ids().slice(6)).toEqual(["a3", "a2"]);

    previews.forgetFailures();
    previews.get("b0");
    for (const { answer } of asked.slice(2)) answer("https://mc/x");
    await tick();
    expect(ids().slice(8)).toEqual(["b0"]);
    asked[8]!.answer("https://mc/b0");
    await previews.settled();
    expect(previews.get("a9").link.state).toBe("ready");
    // Back in the first thread, one that waited is asked for again.
    expect(previews.get("a1").link.state).toBe("pending");
    await tick();
    expect(ids().slice(9)).toEqual(["a1"]);
  });

  it("draws an image on its way, and not one that failed or a terminal without images", async () => {
    const previewsOf = (inlineImages: boolean) =>
      createAttachmentPreviews({
        client: {
          getAttachmentUrl: async () => "https://mc/a",
          getAttachmentImage: async () => {
            throw new Error("gone");
          },
        } as never,
        inlineImages,
        nowMs: () => 0,
        onChange: () => {},
      });

    const previews = previewsOf(true);
    expect(previews.get("a", "image").draws).toBe(true);
    await previews.settled();
    expect(previews.get("a", "image").draws).toBe(false);
    expect(previewsOf(false).get("a", "image").draws).toBe(false);
  });
});
