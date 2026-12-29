import { describe, expect, it } from "bun:test";

import { attachmentMimeType, playableAttachment } from "./attachmentKind.ts";

describe("attachment kinds", () => {
  it("reads a TypeScript file as text, whatever video type it came with", () => {
    for (const mimeType of ["video/mp2t", "video/vnd.dlna.mpeg-tts", "Video/MP2T; charset=x"])
      for (const name of ["clamp.ts", "clamp.d.ts", "Cart.TSX", "a.mts", "a.cts"]) {
        expect(attachmentMimeType({ name, mimeType })).toBe("text/plain");
        expect(playableAttachment({ name, mimeType })).toBeNull();
      }
  });

  it("keeps every other type", () => {
    expect(playableAttachment({ name: "demo.mp4", mimeType: "video/mp4" })).toBe("video");
    expect(playableAttachment({ name: "stream.m2ts", mimeType: "video/mp2t" })).toBe("video");
    expect(playableAttachment({ name: "note.m4a", mimeType: "audio/mp4" })).toBe("audio");
    expect(playableAttachment({ name: "clamp.ts", mimeType: "text/typescript" })).toBeNull();
    expect(playableAttachment({ name: "report.pdf", mimeType: "application/pdf" })).toBeNull();
    expect(playableAttachment({ name: "raw", mimeType: "" })).toBeNull();
  });
});
