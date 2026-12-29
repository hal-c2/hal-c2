// @effect-diagnostics globalFetch:off
import type { ImagePreview } from "@hal-c2/opentui-image";

import { attachmentMimeType } from "@hal-c2/shared/attachmentKind";

import type { TuiClient } from "../connection.ts";
import type { SentAttachment } from "./sentAttachments.ts";

/** The name and type an attachment was sent with. */
interface ServedAs {
  readonly name: string;
  readonly mimeType: string;
}

/** Where an attachment's link stands: resolving, resolved to a URL, or unavailable. */
export type AttachmentLink =
  | { readonly state: "pending" }
  | { readonly state: "ready"; readonly url: string }
  | { readonly state: "unavailable" };

export interface AttachmentPreview {
  readonly link: AttachmentLink;
  /** The decoded preview, once loaded; null while loading, refused, failed or not drawn. */
  readonly image: ImagePreview | null;
  /** The terminal draws a preview for it: one that is loaded, or still on its way. */
  readonly draws: boolean;
}

export interface AttachmentPreviews {
  /**
   * What the timeline shows for an attachment; starts resolving it the first time. Its link
   * serves a `file` under the name and type it was sent with. One whose message is still
   * on its way is never asked for: it shows what the draft drew.
   */
  readonly get: (
    attachmentId: string,
    kind?: "image" | "file",
    file?: Partial<ServedAs> & Pick<SentAttachment, "sending" | "preview">,
  ) => AttachmentPreview;
  /**
   * The attachments are being shown anew (another thread opened): forget
   * unavailable links and failed previews, so showing them again retries.
   */
  readonly forgetFailures: () => void;
  /** Resolves once every link and preview requested so far has landed. */
  readonly settled: () => Promise<void>;
}

/**
 * The MC's attachment links last an hour; a link older than this is asked for
 * again, a little early so a click never meets a dead one.
 */
export const ATTACHMENT_LINK_TTL_MS = 50 * 60_000;

/** A refresh that failed keeps the link it had and is tried again this much later. */
const REFRESH_RETRY_MS = 60_000;

/** The attachment's address on its thread's machine, serving a file as what it was sent as. */
export const askForUrl = (
  client: Pick<TuiClient, "getAttachmentUrl">,
  id: string,
  file?: ServedAs,
): Promise<string | null> =>
  file
    ? client.getAttachmentUrl(id, { fileName: file.name, mimeType: attachmentMimeType(file) })
    : client.getAttachmentUrl(id);

/** The first `max` bytes at `url`; the rest is not fetched. */
export async function fetchStart(url: string, max: number) {
  const response = await globalThis.fetch(url, { signal: AbortSignal.timeout(60_000) });
  if (!response.ok) throw new Error(`the server answered ${response.status}`);
  const chunks: Uint8Array[] = [];
  let length = 0;
  for await (const chunk of response.body ?? []) {
    chunks.push(chunk);
    length += chunk.byteLength;
    if (length > max) break;
  }
  return { bytes: Buffer.concat(chunks).subarray(0, max), truncated: length > max };
}

/** Addresses asked for at once: a thread with hundreds of images would hold up all else it asks. */
export const MOST_ADDRESSES_ASKED = 6;

interface Entry {
  link: AttachmentLink;
  /** When the link was resolved (epoch ms); null while it is still being asked for. */
  resolvedAt: number | null;
  image: ImagePreview | null;
  /** The preview was asked for and did not arrive (network error, too large, undecodable). */
  failed: boolean;
  /** A file has a link to open but no preview to draw. */
  readonly kind: "image" | "file";
  readonly servedAs: ServedAs | undefined;
}

const PENDING: AttachmentLink = { state: "pending" };

/**
 * The timeline's image attachments (port of MessagesTimeline's
 * AttachmentPreview effect): resolve each attachment's link once, then load
 * its preview when the terminal draws inline images. `onChange` republishes
 * the timeline when a link or preview lands.
 */
export function createAttachmentPreviews(options: {
  readonly client: Pick<TuiClient, "getAttachmentUrl" | "getAttachmentImage">;
  readonly inlineImages: boolean;
  /** The clock links age by (default: the real one). */
  readonly nowMs?: () => number;
  readonly onChange: () => void;
}): AttachmentPreviews {
  const { client } = options;
  const nowMs = options.nowMs ?? Date.now;
  const entries = new Map<string, Entry>();
  const inFlight = new Set<Promise<unknown>>();
  const track = <T>(promise: Promise<T>): Promise<T> => {
    inFlight.add(promise);
    const done = () => inFlight.delete(promise);
    promise.then(done, done);
    return promise;
  };

  let asking = 0;
  /** What waits its turn, the last wanted first: a thread opens at its end, and shows that. */
  const waiting: Array<{ readonly ask: () => void; readonly leave: () => void }> = [];
  const askNext = () => {
    const next = asking < MOST_ADDRESSES_ASKED ? waiting.pop() : undefined;
    if (next === undefined) return;
    next.ask();
    askNext();
  };
  const address = (id: string, entry: Entry): Promise<string | null> =>
    new Promise((resolve) => {
      waiting.push({
        ask: () => {
          asking += 1;
          void askForUrl(client, id, entry.servedAs)
            .catch(() => null)
            .then((url) => {
              asking -= 1;
              resolve(url);
              askNext();
            });
        },
        leave: () => {
          if (entry.link.state === "pending") entries.delete(id);
          resolve(null);
        },
      });
      // Once all that is drawn with it is known, so that the last of it goes first.
      queueMicrotask(askNext);
    });

  const start = (id: string, kind: Entry["kind"], file: Partial<ServedAs> = {}): Entry => {
    const { name, mimeType } = file;
    const servedAs = kind === "file" && name && mimeType ? { name, mimeType } : undefined;
    const asked = { link: PENDING, resolvedAt: null, image: null, failed: false };
    const entry: Entry = { ...asked, kind, servedAs };
    entries.set(id, entry);
    resolve(id, entry);
    return entry;
  };

  /**
   * Ask for the link (again); an image already drawn stays drawn meanwhile. A refresh
   * that fails keeps the link, which may still work, and tries again shortly.
   */
  const resolve = (attachmentId: string, entry: Entry): void => {
    const previous = entry.link;
    entry.resolvedAt = null;
    void track(
      (async () => {
        const url = await address(attachmentId, entry);
        if (entries.get(attachmentId) !== entry) return;
        if (!url && previous.state === "ready") {
          entry.resolvedAt = nowMs() - ATTACHMENT_LINK_TTL_MS + REFRESH_RETRY_MS;
          return;
        }
        entry.link = url ? { state: "ready", url } : { state: "unavailable" };
        entry.resolvedAt = nowMs();
        options.onChange();
        if (!url || !options.inlineImages || entry.kind === "file" || entry.image) return;
        const image = await client.getAttachmentImage(attachmentId, url).catch(() => null);
        if (entries.get(attachmentId) !== entry) return;
        entry.image = image;
        entry.failed = image === null;
        options.onChange();
      })(),
    );
  };

  return {
    get: (attachmentId, kind = "image", file) => {
      if (file?.sending) {
        const image = (options.inlineImages && file.preview) || null;
        return { link: PENDING, image, draws: image !== null };
      }
      const entry = entries.get(attachmentId) ?? start(attachmentId, kind, file);
      if (entry.resolvedAt !== null && nowMs() - entry.resolvedAt >= ATTACHMENT_LINK_TTL_MS) {
        resolve(attachmentId, entry);
      }
      const { link, image, failed } = entry;
      const lost = failed || link.state === "unavailable";
      return { link, image, draws: image !== null || (options.inlineImages && !lost) };
    },
    forgetFailures: () => {
      // The thread they waited for is not on screen now; it asks again when it is.
      for (const { leave } of waiting.splice(0)) leave();
      for (const [id, entry] of entries) {
        if (entry.failed || entry.link.state === "unavailable") entries.delete(id);
      }
    },
    settled: async () => {
      while (inFlight.size > 0) await Promise.allSettled(inFlight);
    },
  };
}
