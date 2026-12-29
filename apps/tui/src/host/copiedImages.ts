import { type ChatAttachment, PROVIDER_SEND_TURN_MAX_IMAGE_BYTES } from "@hal-c2/contracts";

import type { TuiClient } from "../connection.ts";
import { pathLine } from "../controlCharacters.ts";
import { fetchStart } from "./attachmentPreviews.ts";

/** An image that was copied, read from its machine only once it is pasted. */
export interface CopiedImage {
  readonly id: string;
  readonly name: string;
  readonly mimeType: string;
  readonly read: () => Promise<Uint8Array>;
}

/** The images of a message that has nothing else, which are what copying it gives. */
export const onlyImages = (
  { attachments = [] }: { readonly attachments?: ReadonlyArray<ChatAttachment> | undefined },
  text: string,
): ReadonlyArray<ChatAttachment> => {
  const images = attachments.filter(({ type }) => type === "image");
  return images.length === attachments.length && text.trim() === "" ? images : [];
};

/** What the user is told once a message's images are on the clipboard. */
export const IMAGES_COPIED = "Images copied: paste them in a prompt to attach them.";

export interface CopiedImages {
  /** Put text on the clipboard: whatever images were copied before are let go. */
  readonly copyText: (text: string) => boolean;
  /** Put a message's images on the clipboard; false when the terminal has none. */
  readonly copyImages: (threadId: string, images: ReadonlyArray<ChatAttachment>) => boolean;
  /** The images a paste of `text` stands for: those of the last copy, when it is that text. */
  readonly pasted: (text: string) => ReadonlyArray<CopiedImage> | null;
}

/**
 * A terminal's clipboard holds only text. Copied images go there as their names with their ids,
 * which nothing else reads as, and this client remembers what it wrote: pasted text that merely
 * looks the same, from an agent or another machine, attaches nothing.
 */
export function createCopiedImages(
  client: Pick<TuiClient, "getAttachmentUrl">,
  copy: (text: string) => boolean,
): CopiedImages {
  let held: { readonly text: string; readonly images: ReadonlyArray<CopiedImage> } | null = null;
  const copyText = (text: string) => {
    held = null;
    return copy(text);
  };
  return {
    copyText,
    copyImages: (threadId, images) => {
      const text = images
        .map(({ id, name }) => `![${pathLine(name)}](attachment:${id})`)
        .join("\n");
      if (!copyText(text)) return false;
      held = {
        text,
        images: images.map(({ id, name, mimeType }) => ({
          id,
          name: pathLine(name),
          mimeType,
          read: async () => {
            const url = await client.getAttachmentUrl(id, undefined, threadId);
            if (url === null) throw new Error("the machine that has it did not give it out");
            const max = PROVIDER_SEND_TURN_MAX_IMAGE_BYTES;
            const { bytes, truncated } = await fetchStart(url, max);
            if (truncated) throw new Error("it is larger than an image can be");
            return bytes;
          },
        })),
      };
      return true;
    },
    // A terminal may end pasted lines with a carriage return.
    pasted: (text) =>
      held !== null && text.replace(/\r\n?/g, "\n").trim() === held.text ? held.images : null,
  };
}
