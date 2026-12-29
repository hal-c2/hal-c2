import { describe, expect, it } from "bun:test";
import { type ChatAttachment, PROVIDER_SEND_TURN_MAX_IMAGE_BYTES } from "@hal-c2/contracts";

import { createCopiedImages } from "./copiedImages.ts";

const image = (id: string, name: string) =>
  ({ type: "image", id, name, mimeType: "image/png", sizeBytes: 3 }) as unknown as ChatAttachment;

function setup({ clipboard = true, url = "data:image/png;base64,AQID" as string | null } = {}) {
  const written: string[] = [];
  const asked: unknown[][] = [];
  const copies = createCopiedImages(
    {
      getAttachmentUrl: async (...args) => {
        asked.push(args);
        return url;
      },
    },
    (text) => {
      if (clipboard) written.push(text);
      return clipboard;
    },
  );
  return { copies, written, asked };
}

describe("images copied from a message", () => {
  it("come back in their order, read from the thread's machine only then", async () => {
    const { copies, written, asked } = setup();
    // Two of one name are two images.
    expect(copies.copyImages("t1", [image("b", "cart.png"), image("a", "cart.png")])).toBe(true);
    const pasted = copies.pasted(written[0]!)!;
    expect(pasted.map(({ id, name }) => [id, name])).toEqual([
      ["b", "cart.png"],
      ["a", "cart.png"],
    ]);
    expect(asked).toEqual([]);
    expect([...(await pasted[1]!.read())]).toEqual([1, 2, 3]);
    expect(asked).toEqual([["a", undefined, "t1"]]);
    // A terminal may end the lines its own way.
    expect(copies.pasted(`${written[0]!.replaceAll("\n", "\r\n")}\r`)).toBe(pasted);
  });

  it("are not taken from text that only looks the same", () => {
    const { copies, written } = setup();
    expect(copies.pasted("![cart.png](attachment:a)")).toBeNull();
    copies.copyImages("t1", [image("a", "cart.png")]);
    expect(copies.pasted("![cart.png](attachment:other)")).toBeNull();
    expect(copies.pasted(`see ${written[0]}`)).toBeNull();
  });

  it("are let go by the next copy of text", () => {
    const { copies, written } = setup();
    copies.copyImages("t1", [image("a", "cart.png")]);
    copies.copyText("words");
    expect(copies.pasted(written[0]!)).toBeNull();
    expect(copies.pasted("words")).toBeNull();
  });

  it("are not held when the terminal has no clipboard", () => {
    const { copies } = setup({ clipboard: false });
    expect(copies.copyImages("t1", [image("a", "cart.png")])).toBe(false);
    expect(copies.pasted("![cart.png](attachment:a)")).toBeNull();
  });

  it("carry no control characters from their names", () => {
    const { copies, written } = setup();
    copies.copyImages("t1", [image("a", "ca\u001b]52;c;x\u0007rt\n.png")]);
    // eslint-disable-next-line no-control-regex
    expect(written[0]).not.toMatch(/[\u0000-\u001f\u007f-\u009f]/);
    expect(copies.pasted(written[0]!)).toHaveLength(1);
  });

  it("say why one cannot be read", async () => {
    const gone = setup({ url: null });
    gone.copies.copyImages("t1", [image("a", "cart.png")]);
    await expect(gone.copies.pasted(gone.written[0]!)![0]!.read()).rejects.toThrow("did not give");
    const bytes = Buffer.alloc(PROVIDER_SEND_TURN_MAX_IMAGE_BYTES + 1).toString("base64");
    const large = setup({ url: `data:image/png;base64,${bytes}` });
    large.copies.copyImages("t1", [image("a", "cart.png")]);
    await expect(large.copies.pasted(large.written[0]!)![0]!.read()).rejects.toThrow("larger");
  });
});
