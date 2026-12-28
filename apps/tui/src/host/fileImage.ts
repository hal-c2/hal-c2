// A project's image, opened in the file viewer: told by its file name's own extension, read
// whole from the MC and drawn where the terminal can.
import { chatImageMimeTypeForPath, PROVIDER_SEND_TURN_MAX_IMAGE_BYTES } from "@hal-c2/contracts";
import { decodeImage, type ImagePreview } from "@hal-c2/opentui-image";

import type { ImageDecoder } from "../composerAttachments.ts";
import type { TuiClient } from "../connection.ts";

/** Why an image cannot be edited here. */
export const IMAGE_READ_ONLY = "An image can't be edited as text.";

/** Whether `path` opens as an image: by what its own name ends in, and by nothing after that. */
export const isImageFile = (path: string) => chatImageMimeTypeForPath(path) !== null;

/** An image to draw, or a line saying why it is not drawn. */
export type FileImage = { readonly preview: ImagePreview } | { readonly note: string };

const decodePreview: ImageDecoder = (encoded) =>
  decodeImage(encoded, { maxWidth: 720, maxHeight: 480 });

/**
 * The image at `path`, or null when the file has to be read as text: there is none, the MC
 * refuses it as an image, or it is an SVG that is not drawn, whose text says more than a note.
 */
export async function readFileImage(input: {
  readonly client: Pick<TuiClient, "readFileBase64">;
  /** Whether the terminal draws images. */
  readonly draws: boolean;
  readonly decode?: ImageDecoder | undefined;
  readonly cwd: string;
  readonly path: string;
}): Promise<FileImage | null> {
  const vector = /\.svg$/i.test(input.path);
  if (!input.draws && vector) return null;
  const file = await input.client.readFileBase64(input.cwd, input.path);
  if (file === null) return null;
  const note = (why: string) => (vector ? null : { note: why });
  if (!input.draws) return note("This is an image, which this terminal can't draw.");
  if (file.truncated) {
    const limit = PROVIDER_SEND_TURN_MAX_IMAGE_BYTES / (1024 * 1024);
    return note(`Images larger than ${limit} MB are not drawn.`);
  }
  try {
    const encoded = Buffer.from(file.contents, "base64");
    return { preview: await (input.decode ?? decodePreview)(encoded) };
  } catch {
    return note("This image could not be drawn.");
  }
}
