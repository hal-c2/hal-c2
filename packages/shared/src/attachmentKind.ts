/** Types an operating system gives `clamp.ts`, whose extension MPEG streams had first. */
const TYPESCRIPT_TAKEN_FOR_VIDEO = new Set(["video/mp2t", "video/vnd.dlna.mpeg-tts"]);

interface NamedFile {
  readonly name: string;
  readonly mimeType: string;
}

const bareType = (mimeType: string) => mimeType.split(";")[0]!.trim().toLowerCase();

/** The type to read a file as: a TypeScript file that arrived as a video is text. */
export function attachmentMimeType({ name, mimeType }: NamedFile): string {
  const typeScript = /\.[cm]?tsx?$/i.test(name);
  return typeScript && TYPESCRIPT_TAKEN_FOR_VIDEO.has(bareType(mimeType)) ? "text/plain" : mimeType;
}

/** Whether a sent file is one to play; null for any other, code included. */
export function playableAttachment(file: NamedFile): "video" | "audio" | null {
  const kind = bareType(attachmentMimeType(file)).split("/")[0];
  return kind === "video" || kind === "audio" ? kind : null;
}
