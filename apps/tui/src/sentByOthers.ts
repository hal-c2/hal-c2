import type { OrchestrationV2ThreadProjection } from "@hal-c2/contracts";

import { clip, oneLine, plainLines } from "./format.ts";

// Messages in the user's place that the user did not write: an automation's prompt, and what
// another agent sent. The MC says who sent one; its words are only read for the prefix an older
// MC put on an automation's prompt instead. What HAL-C2 sends itself is neither.

type ProjectedMessage = OrchestrationV2ThreadProjection["messages"][number];

export type OtherSender =
  | {
      readonly kind: "automation";
      readonly taskId: string | null;
      /** What an older MC wrote before the prompt, which is not drawn; "" on every other message. */
      readonly prefix: string;
    }
  | { readonly kind: "agent"; readonly threadId: string | null };

const PREFIX_START = "[Triggered by schedule task: ";
const PREFIX = /^\[Triggered by schedule task: [^\r\n]+\]\r?\n\r?\n/;
const LEGACY_MESSAGE_ID = /^scheduled-task-message:(.+):\d+:(?:scheduled|manual)$/;

/** Who sent a user message, when it was an automation or another agent. */
export function otherSenderOf(message: ProjectedMessage): OtherSender | null {
  if (message.role !== "user") return null;
  if (message.scheduledTaskId) {
    return { kind: "automation", taskId: message.scheduledTaskId, prefix: "" };
  }
  const prefix = message.text.startsWith(PREFIX_START) ? PREFIX.exec(message.text)?.[0] : undefined;
  if (prefix) {
    const taskId = LEGACY_MESSAGE_ID.exec(message.id)?.[1] ?? null;
    // Without the MC's word for it, these are words the user typed.
    if (taskId !== null || message.createdBy === "agent") {
      return { kind: "automation", taskId, prefix };
    }
  }
  if (message.createdBy !== "agent") return null;
  const threadId = message.senderThreadId ?? null;
  // What resumes a turn after a restart is the MC's own, though it is stored as an agent's.
  return threadId === null && message.creationSource === "server"
    ? null
    : { kind: "agent", threadId };
}

/** The sender the adapter put on a message of the thread; null on the user's own. */
export const sentByOther = (message: object): OtherSender | null =>
  (message as { readonly sentByOther?: OtherSender }).sentByOther ?? null;

/** One line of a text or title from elsewhere, without control characters. */
const lineOf = (text: string) => oneLine(plainLines(text)).trim();
const firstLineOf = (text: string) => lineOf(/^.*\S.*$/m.exec(text)?.[0] ?? "");

export interface OtherLabel {
  /** "Automation", or the title of the thread whose agent sent it. */
  readonly name: string;
  /** The automation's title, or else the first line of what was sent; may be empty. */
  readonly detail: string;
}

/** What a message from others is called. `title` is the automation's or the thread's, when known. */
export function otherLabel(sender: OtherSender, title: string | null, text: string): OtherLabel {
  const named = title === null ? "" : lineOf(title);
  return sender.kind === "automation"
    ? { name: "Automation", detail: named || firstLineOf(text) }
    : { name: named || "Agent", detail: firstLineOf(text) };
}

/** The label in `width` cells: the name gives way to at most half when there is more to say. */
export function fitLabel({ name, detail }: OtherLabel, width: number): OtherLabel {
  if (detail === "") return { name: clip(name, Math.max(1, width)), detail };
  const wanted = Bun.stringWidth(detail);
  const room = Math.max(1, width - 3);
  const shown = clip(name, Math.max(1, Math.ceil(room / 2), room - wanted));
  return { name: shown, detail: clip(detail, Math.max(1, room - Bun.stringWidth(shown))) };
}
