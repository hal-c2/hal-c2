import { describe, expect, it } from "bun:test";

import { ATTACHMENT_LINK_TTL_MS, createAttachmentPreviews } from "./attachmentPreviews.ts";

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
