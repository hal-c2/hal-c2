/**
 * Files on their way to the MC, and the messages that wait for them.
 *
 * A file uploads from the moment a draft or an answer holds it. A message sent
 * before its files are there waits here and is then either started, once every
 * file it was sent with has arrived, or handed back to the composer with
 * everything it held.
 *
 * `step` is pure: it answers with the next state and what to do. Every upload
 * and dispatch it asks for is answered once, with `uploaded` or `failed`, and
 * with `started` or `refused`. `uploads.ts` runs it.
 */

/** Uploads that run side by side; the rest wait their turn. */
export const MAX_UPLOADS = 3;

export interface OutboxUpload {
  /** The machine whose MC takes the file; null until that is known. */
  readonly place: string | null;
  /** "lost": the connection went away under it, so it starts again once that is back. */
  readonly phase: "waiting" | "uploading" | "done" | "failed" | "lost";
  /** The upload that may answer for this file; an answer from an older one is left over. */
  readonly attempt: number;
  readonly attachmentId: string | null;
  /** What that attempt sent, for the message to name; null until the file is there. */
  readonly sizeBytes: number | null;
  readonly reason: string | null;
}

export interface OutboxMessage {
  readonly id: string;
  /** The conversation it goes to. Its messages start in the order they were sent. */
  readonly lane: string;
  readonly files: ReadonlyArray<string>;
  /** "lost": the MC may have it, so it is only ever sent again, under the same id. */
  readonly phase: "waiting" | "sending" | "lost";
  readonly attempt: number;
}

export interface Outbox {
  readonly online: boolean;
  readonly uploads: ReadonlyMap<string, OutboxUpload>;
  /** The attempts not answered yet, those for files nobody wants any more included. */
  readonly running: ReadonlySet<number>;
  readonly messages: ReadonlyArray<OutboxMessage>;
  /** Uploads nobody wants, to discard once the MC can be reached. */
  readonly leftovers: ReadonlyArray<{ readonly place: string; readonly attachmentId: string }>;
  /** Counts every upload and dispatch, so each has a number of its own. */
  readonly attempts: number;
  /** The last of them from before the connection came back. */
  readonly beforeReconnect: number;
}

export type OutboxEvent =
  /** Every file a draft, an answer or a waiting message holds now, and the machine it is for. */
  | { readonly type: "held"; readonly files: ReadonlyMap<string, string | null> }
  | {
      readonly type: "uploaded";
      readonly file: string;
      readonly attempt: number;
      readonly place: string;
      readonly attachmentId: string;
      readonly sizeBytes: number;
    }
  | {
      readonly type: "failed";
      readonly file: string;
      readonly attempt: number;
      readonly reason: string;
      readonly lost: boolean;
    }
  | { readonly type: "retry"; readonly file: string }
  | {
      readonly type: "send";
      readonly id: string;
      readonly lane: string;
      readonly files: ReadonlyArray<string>;
    }
  /** A message an earlier outbox sent, whose answer never came, with its files as uploaded. */
  | {
      readonly type: "unsettled";
      readonly id: string;
      readonly lane: string;
      readonly uploads: ReadonlyMap<string, OutboxUpload>;
    }
  | { readonly type: "started"; readonly id: string }
  /** The MC took these with something that is no message here, such as an ask from a page. */
  | { readonly type: "taken"; readonly files: ReadonlyArray<string> }
  | {
      readonly type: "refused";
      readonly id: string;
      readonly reason: string;
      readonly lost: boolean;
    }
  | { readonly type: "takeBack"; readonly id: string }
  | { readonly type: "disconnect" }
  | { readonly type: "reconnect" };

export type OutboxEffect =
  | {
      readonly type: "upload";
      readonly file: string;
      readonly attempt: number;
      readonly place: string;
    }
  | { readonly type: "discard"; readonly place: string; readonly attachmentId: string }
  | { readonly type: "dispatch"; readonly id: string }
  | { readonly type: "handBack"; readonly id: string; readonly reason: string | null };

export const emptyOutbox = (online: boolean): Outbox => ({
  online,
  uploads: new Map(),
  running: new Set(),
  messages: [],
  leftovers: [],
  attempts: 0,
  beforeReconnect: 0,
});

const WAITING = {
  phase: "waiting",
  attempt: 0,
  attachmentId: null,
  sizeBytes: null,
  reason: null,
} as const;

export function step(
  outbox: Outbox,
  event: OutboxEvent,
): readonly [Outbox, ReadonlyArray<OutboxEffect>] {
  let { online, attempts, beforeReconnect } = outbox;
  let messages = outbox.messages;
  const uploads = new Map(outbox.uploads);
  const running = new Set(outbox.running);
  const leftovers = [...outbox.leftovers];
  const effects: OutboxEffect[] = [];

  /** What a lost attempt does next: starts again if the connection has come back since. */
  const afterLoss = (attempt: number) =>
    online && attempt <= beforeReconnect ? ("waiting" as const) : ("lost" as const);
  /** The file is no longer wanted where it is. */
  const leave = (upload: OutboxUpload) => {
    if (upload.place !== null && upload.attachmentId !== null) {
      leftovers.push({ place: upload.place, attachmentId: upload.attachmentId });
    }
  };
  const without = (id: string) => {
    messages = messages.filter((message) => message.id !== id);
  };
  const handBack = (id: string, reason: string | null) => {
    without(id);
    effects.push({ type: "handBack", id, reason });
  };

  switch (event.type) {
    case "held": {
      const filesOf = (sent: ReadonlyArray<OutboxMessage>) =>
        new Set(sent.flatMap((message) => message.files));
      const sent = filesOf(messages);
      // The MC may have been given these: they stay as they were named to it.
      const asked = filesOf(messages.filter(({ phase }) => phase !== "waiting"));
      for (const [file, upload] of uploads) {
        if (event.files.has(file) || sent.has(file)) continue;
        leave(upload);
        uploads.delete(file);
      }
      for (const [file, place] of event.files) {
        const upload = uploads.get(file);
        if (upload && (asked.has(file) || place === null || upload.place === place)) continue;
        if (upload) leave(upload);
        uploads.set(file, { ...WAITING, place });
      }
      break;
    }
    case "uploaded": {
      running.delete(event.attempt);
      const upload = uploads.get(event.file);
      if (upload?.phase === "uploading" && upload.attempt === event.attempt) {
        uploads.set(event.file, {
          ...upload,
          phase: "done",
          attachmentId: event.attachmentId,
          sizeBytes: event.sizeBytes,
        });
      } else {
        leftovers.push({ place: event.place, attachmentId: event.attachmentId });
      }
      break;
    }
    case "failed": {
      running.delete(event.attempt);
      const upload = uploads.get(event.file);
      if (upload?.phase !== "uploading" || upload.attempt !== event.attempt) break;
      uploads.set(event.file, {
        ...upload,
        ...(event.lost || !online
          ? { phase: afterLoss(event.attempt) }
          : { phase: "failed" as const, reason: event.reason }),
      });
      break;
    }
    case "retry": {
      const upload = uploads.get(event.file);
      if (upload?.phase === "failed") uploads.set(event.file, { ...WAITING, place: upload.place });
      break;
    }
    case "send":
      messages = [
        ...messages,
        { id: event.id, lane: event.lane, files: event.files, phase: "waiting", attempt: 0 },
      ];
      break;
    case "unsettled":
      for (const [file, upload] of event.uploads) uploads.set(file, upload);
      messages = [
        {
          id: event.id,
          lane: event.lane,
          files: [...event.uploads.keys()],
          phase: online ? "waiting" : "lost",
          attempt: 0,
        },
        ...messages,
      ];
      break;
    case "started": {
      const started = messages.find((message) => message.id === event.id);
      without(event.id);
      // The MC made the files the message's own.
      for (const file of started?.files ?? []) uploads.delete(file);
      break;
    }
    case "taken":
      // It copies them once it has answered, so discarding them now could come first.
      for (const file of event.files) uploads.delete(file);
      break;
    case "refused":
      if (!messages.some((message) => message.id === event.id)) break;
      if (event.lost || !online) {
        messages = messages.map((message) =>
          message.id === event.id ? { ...message, phase: afterLoss(message.attempt) } : message,
        );
      } else {
        handBack(event.id, event.reason);
      }
      break;
    case "takeBack":
      if (messages.some((message) => message.id === event.id && message.phase === "waiting")) {
        handBack(event.id, null);
      }
      break;
    case "disconnect":
      online = false;
      break;
    case "reconnect":
      online = true;
      beforeReconnect = attempts;
      for (const [file, upload] of uploads) {
        if (upload.phase === "lost") uploads.set(file, { ...WAITING, place: upload.place });
      }
      messages = messages.map((message) =>
        message.phase === "lost" ? { ...message, phase: "waiting" } : message,
      );
      break;
  }

  for (const message of messages) {
    if (message.phase !== "waiting") continue;
    const failed = message.files.find(
      (file) => (uploads.get(file)?.phase ?? "failed") === "failed",
    );
    if (failed !== undefined) {
      handBack(message.id, uploads.get(failed)?.reason ?? "A file was not uploaded.");
    }
  }
  if (online) {
    for (const { place, attachmentId } of leftovers.splice(0)) {
      effects.push({ type: "discard", place, attachmentId });
    }
    for (const [file, upload] of uploads) {
      if (running.size >= MAX_UPLOADS) break;
      if (upload.phase !== "waiting" || upload.place === null) continue;
      attempts += 1;
      running.add(attempts);
      uploads.set(file, { ...upload, phase: "uploading", attempt: attempts });
      effects.push({ type: "upload", file, attempt: attempts, place: upload.place });
    }
    const busy = new Set<string>();
    messages = messages.map((message) => {
      const first = !busy.has(message.lane);
      busy.add(message.lane);
      const ready =
        first &&
        message.phase === "waiting" &&
        message.files.every((file) => uploads.get(file)?.phase === "done");
      if (!ready) return message;
      effects.push({ type: "dispatch", id: message.id });
      attempts += 1;
      return { ...message, phase: "sending", attempt: attempts };
    });
  }
  return [{ online, uploads, running, messages, leftovers, attempts, beforeReconnect }, effects];
}
