import { playableAttachment } from "@hal-c2/shared/attachmentKind";

import { pathLine } from "../controlCharacters.ts";
import { clip } from "../format.ts";
import { fileGlyph, usesNerdFont } from "../icons.ts";
import type { Palette } from "../theme.ts";
import type { DraftContent } from "./draft.ts";
import { chunk, styled } from "./styledText.ts";
import type { TimelineLine } from "./timelineState.ts";

// What a message was sent with, and where each of it stands: images and videos above the
// bubble, files in it, and what was sent without words on its own with no bubble behind it.

export interface SentAttachment {
  readonly type?: string;
  readonly id: string;
  readonly name: string;
  readonly mimeType?: string;
  readonly sizeBytes: number;
  /** `_tag: "pasted-text"` for a long paste; a snapshot says its window instead. */
  readonly source?: object | undefined;
  /** Its message is still on its way: nothing of it can be opened yet. */
  readonly sending?: boolean;
}

/** What stands on the message in place of a file's type and size until it is sent. */
export const SENDING = "Sending…";

const playable = ({ type, name, mimeType = "" }: SentAttachment) =>
  type === "file" ? playableAttachment({ name, mimeType }) : null;

/** What a file is called: a long paste that became one never had the name it was given. */
export const sentName = ({ name, source }: SentAttachment): string =>
  source && "_tag" in source && source._tag === "pasted-text" ? "Pasted text" : pathLine(name);

export function sentGlyph(file: SentAttachment): string {
  const plays = playable(file);
  if (plays) return plays === "video" ? "▶" : "♪";
  return usesNerdFont() ? fileGlyph(file.name) : "▤";
}

/** Whether every one of them has a place of its own; a kind this build does not know has none. */
const known = ({ type }: SentAttachment) => type === "image" || type === "file";

/**
 * Which attachments stand `above` the bubble, `inside` it, or `alone` with no bubble at all, and
 * which are `voices`, each in a further bubble of its own.
 */
export function placeSent<T extends SentAttachment>(attachments: ReadonlyArray<T>, words: boolean) {
  const none: ReadonlyArray<T> = [];
  if (words) {
    const shown = (one: T) => one.type === "image" || playable(one) === "video";
    return {
      above: attachments.filter(shown),
      inside: attachments.filter((one) => !shown(one)),
      alone: none,
      voices: none,
    };
  }
  if (!attachments.every(known))
    return { above: none, inside: attachments, alone: none, voices: none };
  const voice = (one: T) => playable(one) === "audio";
  const voices = attachments.filter(voice);
  const alone = attachments.filter((one) => !voice(one));
  // The message's own bubble holds the first voice note when nothing else was sent.
  return alone.length === 0
    ? { above: none, inside: voices.slice(0, 1), alone, voices: voices.slice(1) }
    : { above: none, inside: none, alone, voices };
}

/** A video is a line with its address, as in a bubble; any other file sent alone is a card. */
export const isCard = (attachment: SentAttachment) =>
  attachment.type === "file" && playable(attachment) === null;

/** A draft's images and files as what its message shows until the thread has it. */
export function sendingAttachments(content: DraftContent): ReadonlyArray<SentAttachment> {
  const stored = (content.stored ?? []).map(({ attachment }) => attachment);
  const images = content.images.map(({ upload }, at) => ({ ...upload, id: `image-${at}` }));
  const files = (content.files ?? []).map((file) => ({ type: "file", ...file }));
  return [...stored, ...images, ...files].map((one) => {
    const { type, id, name, mimeType } = one;
    return { type, id, name, mimeType, sizeBytes: 0, sending: true };
  });
}

/** The card: its icon and name, and under them its type and size with what can be done with it. */
export function fileCard(
  file: SentAttachment,
  details: string,
  width: number,
  palette: Palette,
): TimelineLine[] {
  const part = (text: string, action = "", fg = palette.dim) => ({
    text: styled(chunk(text, { fg })),
    action,
    payload: action === "" ? null : { id: file.id },
  });
  const open = file.sending ? null : "attachment.open";
  const label = `${sentGlyph(file)} ${sentName(file)}`;
  const parts = file.sending
    ? [part(`  ${SENDING}`)]
    : [
        part(`  ${details} · `),
        part("Preview", "attachment.open", palette.accent),
        part(" · "),
        part("⤓ Download", "attachment.download", palette.accent),
      ];
  return [
    {
      text: styled(chunk(clip(label, width), { fg: palette.accent })),
      action: open,
      payload: open && { id: file.id },
      right: null,
      image: null,
      parts: null,
    },
    { text: styled(), action: null, payload: null, right: null, image: null, parts },
  ];
}
