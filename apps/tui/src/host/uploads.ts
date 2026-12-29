import type { ChatFileAttachment } from "@hal-c2/contracts";

import { connectionWasLost, type TuiClient } from "../connection.ts";
import type { DraftContent, DraftFile } from "./draft.ts";
import {
  emptyOutbox,
  type OutboxEffect,
  type OutboxEvent,
  type OutboxUpload,
  step,
} from "./outbox.ts";

/** A file of this machine, opened: its size, and its bytes once they are wanted. */
export interface LocalFile {
  readonly sizeBytes: number;
  readonly mimeType: string;
  readonly read: () => Promise<Uint8Array>;
}

/** A message that waits for its files, or for the messages sent before it. */
export interface OutgoingMessage {
  readonly id: string;
  /** The conversation it goes to. */
  readonly lane: string;
  /** What it was sent with. */
  readonly content: DraftContent;
  /** Sends it, with its files as the MC has them. Asked again after a lost connection. */
  readonly deliver: (files: ReadonlyArray<ChatFileAttachment>) => Promise<void>;
  /** Puts all of it back where it was written; `reason` is null when the user took it back. */
  readonly handBack: (reason: string | null) => void;
}

/** A message whose answer never came: the MC may have it. */
export interface UnsettledMessage extends OutgoingMessage {
  /** Its files, as they were uploaded for it. */
  readonly uploads: ReadonlyMap<string, OutboxUpload>;
}

export interface Uploads {
  /** Looks again at what the drafts and answers hold, once the current change is through. */
  readonly sync: () => void;
  /** Looks at once: before a message takes its files out of the draft that holds them. */
  readonly hold: () => void;
  /** The files as the MC has them, or null while one is still on its way. */
  readonly attachments: (
    files: ReadonlyArray<DraftFile>,
  ) => ReadonlyArray<ChatFileAttachment> | null;
  /** How far a file is; undefined for one nobody holds yet. */
  readonly status: (id: string) => OutboxUpload | undefined;
  /** The MC has these for good, with what was sent: they are forgotten, not discarded. */
  readonly taken: (files: ReadonlyArray<DraftFile>) => void;
  readonly retry: (id: string) => void;
  readonly send: (message: OutgoingMessage) => void;
  /** Goes on with a message an earlier composer sent, ahead of any sent here. */
  readonly settle: (message: UnsettledMessage) => void;
  readonly takeBack: (id: string) => void;
  /** Those not started yet, in the order they were sent. */
  readonly outgoing: () => ReadonlyArray<OutgoingMessage & { readonly sending: boolean }>;
  readonly connectionLost: () => void;
  readonly connectionBack: () => void;
}

/** The desktop's words for what cannot be undone, asked for before its files are there. */
export const WAIT_FOR_UPLOADS =
  "Wait for attachments to finish uploading, or remove failed uploads.";

const errorText = (error: unknown) => (error instanceof Error ? error.message : String(error));

/** Runs the outbox (`outbox.ts`): uploads what is held and sends what waits for it. */
export function createUploads(options: {
  readonly client: Pick<TuiClient, "uploadFile" | "discardUpload">;
  readonly online: boolean;
  readonly open: (path: string) => Promise<LocalFile>;
  /** Every file a draft or an answer holds, with the machine whose MC is to have it. */
  readonly held: () => ReadonlyArray<{ readonly file: DraftFile; readonly place: string | null }>;
  /** The host waits for `work` before it calls itself idle. */
  readonly track: (work: Promise<unknown>) => void;
  readonly changed: () => void;
}): Uploads {
  const { client } = options;
  let outbox = emptyOutbox(options.online);
  let looking = false;
  const files = new Map<string, DraftFile>();
  const messages = new Map<string, OutgoingMessage>();

  const attachments: Uploads["attachments"] = (wanted) => {
    const ready = wanted.flatMap(({ id, name, mimeType }) => {
      const { attachmentId, sizeBytes } = outbox.uploads.get(id) ?? {};
      return attachmentId
        ? [{ type: "file" as const, id: attachmentId, name, mimeType, sizeBytes }]
        : [];
    });
    return ready.length === wanted.length ? (ready as unknown as ChatFileAttachment[]) : null;
  };

  const upload = async ({ file: id, attempt, place }: OutboxEffect & { type: "upload" }) => {
    const file = files.get(id)!;
    try {
      const local = await options.open(file.path).catch(() => {
        throw new Error("it could not be read.");
      });
      const { sizeBytes } = local;
      const attachmentId = await client.uploadFile(
        place,
        { name: file.name, mimeType: file.mimeType, sizeBytes },
        local.read,
      );
      tell({ type: "uploaded", file: id, attempt, place, attachmentId, sizeBytes });
    } catch (error) {
      tell({
        type: "failed",
        file: id,
        attempt,
        reason: `${file.name} was not uploaded: ${errorText(error)}`,
        lost: connectionWasLost(error),
      });
    }
  };
  const dispatch = async (id: string) => {
    const message = messages.get(id)!;
    try {
      await message.deliver(attachments(message.content.files ?? [])!);
      tell({ type: "started", id });
    } catch (error) {
      tell({ type: "refused", id, reason: errorText(error), lost: connectionWasLost(error) });
    }
  };

  function tell(event: OutboxEvent) {
    const [next, effects] = step(outbox, event);
    outbox = next;
    if (event.type === "started") messages.delete(event.id);
    for (const effect of effects) {
      if (effect.type === "upload") options.track(upload(effect));
      else if (effect.type === "dispatch") options.track(dispatch(effect.id));
      else if (effect.type === "discard") {
        // One that stays behind all the same is the MC's to sweep.
        options.track(client.discardUpload(effect.place, effect.attachmentId).catch(() => {}));
      } else {
        const message = messages.get(effect.id)!;
        messages.delete(effect.id);
        message.handBack(effect.reason);
      }
    }
    if (event.type !== "held" || effects.length > 0) options.changed();
  }

  const look = () => {
    const held = options.held();
    for (const { file } of held) files.set(file.id, file);
    tell({ type: "held", files: new Map(held.map(({ file, place }) => [file.id, place])) });
    for (const id of files.keys()) if (!outbox.uploads.has(id)) files.delete(id);
  };

  return {
    // After the change: a file on its way from an answer to a draft is held by neither for a moment.
    sync: () => {
      if (looking) return;
      looking = true;
      options.track(
        Promise.resolve().then(() => {
          looking = false;
          look();
        }),
      );
    },
    attachments,
    status: (id) => outbox.uploads.get(id),
    taken: (taken) => tell({ type: "taken", files: taken.map(({ id }) => id) }),
    retry: (id) => tell({ type: "retry", file: id }),
    hold: look,
    send: (message) => {
      messages.set(message.id, message);
      tell({
        type: "send",
        id: message.id,
        lane: message.lane,
        files: (message.content.files ?? []).map(({ id }) => id),
      });
    },
    settle: (message) => {
      messages.set(message.id, message);
      for (const file of message.content.files ?? []) files.set(file.id, file);
      const { id, lane, uploads } = message;
      tell({ type: "unsettled", id, lane, uploads });
    },
    takeBack: (id) => tell({ type: "takeBack", id }),
    outgoing: () =>
      outbox.messages.map(({ id, phase }) => ({
        ...messages.get(id)!,
        sending: phase !== "waiting",
      })),
    connectionLost: () => tell({ type: "disconnect" }),
    connectionBack: () => tell({ type: "reconnect" }),
  };
}
