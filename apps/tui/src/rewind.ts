import { PROVIDER_SEND_TURN_MAX_ATTACHMENTS, type OrchestrationThread } from "@hal-c2/contracts";

import type { TuiThreadExtras } from "./orchestrationV2Adapter.ts";
import { isWorking, revertableCheckpoints } from "./timeline.ts";

// "Edit from here": rewind the conversation to before one of the user's
// messages and put its prompt and attachments back in the composer. The rules
// below are the desktop's (apps/desktop/shell/src/controllers/rewind.rs), in
// the same order, with the same words.

type Message = OrchestrationThread["messages"][number];

export interface RewindPoint {
  readonly messageId: string;
  /** The message's turn, counting from 1. */
  readonly turn: number;
  readonly text: string;
  readonly attachments: ReadonlyArray<{
    readonly id: string;
    readonly name: string;
    readonly mimeType: string;
  }>;
  /** The turn the rewind goes back to the end of, 0 for the thread's start; null for nowhere. */
  readonly turnCount: number | null;
}

export const REWIND_REFUSALS = {
  provider:
    "This provider does not support reverting conversation history. Start a new thread instead.",
  working: "Interrupt the current turn before reverting checkpoints.",
  noCheckpoint: "There is no checkpoint before this message to rewind to.",
  pending: "Wait for attachments to finish preparing before rewinding.",
  noRoom: "Make room for this message's attachments in the composer before rewinding.",
} as const;

/** The user's messages that carry a prompt, oldest first. */
export const rewindableMessages = (detail: OrchestrationThread): Message[] =>
  detail.messages.filter((message) => message.role === "user" && !message.streaming);

/**
 * Where editing from `messageId` goes back to, or null when the message is not shown. `whole`: the
 * thread's older turns are all loaded, so the first message shown is its first.
 */
export function rewindPoint(
  detail: OrchestrationThread & Pick<TuiThreadExtras, "rewindsToStart">,
  messageId: string,
  whole: boolean,
): RewindPoint | null {
  const messages = rewindableMessages(detail);
  const index = messages.findIndex((message) => message.id === messageId);
  const message = messages[index];
  if (!message) return null;
  // The last finished turn that ended before the message was sent.
  const before = revertableCheckpoints(detail.checkpoints)
    .filter(
      (checkpoint) => checkpoint.status === "ready" && checkpoint.completedAt <= message.createdAt,
    )
    .reduce<number | null>(
      (best, checkpoint) =>
        best === null || checkpoint.checkpointTurnCount > best
          ? checkpoint.checkpointTurnCount
          : best,
      null,
    );
  return {
    messageId,
    turn: index + 1,
    text: message.text,
    attachments: (message.attachments ?? []).map((attachment) => ({
      id: attachment.id,
      name: attachment.name,
      mimeType: attachment.mimeType,
    })),
    turnCount: before ?? (whole && index === 0 && detail.rewindsToStart ? 0 : null),
  };
}

/** Why the thread cannot be asked to rewind to `point`, or null. `forgets`: its provider cannot roll back. */
export function whyNoRewind(
  detail: OrchestrationThread,
  point: RewindPoint,
  forgets: boolean,
): string | null {
  if (forgets) return REWIND_REFUSALS.provider;
  if (isWorking(detail)) return REWIND_REFUSALS.working;
  if (point.turnCount === null) return REWIND_REFUSALS.noCheckpoint;
  return null;
}

/** Why a confirmed rewind cannot bring the attachments back to the composer, or null. */
export function whyNoRoom(
  point: RewindPoint,
  composer: { readonly pending: boolean; readonly attachments: number },
): string | null {
  if (composer.pending) return REWIND_REFUSALS.pending;
  if (composer.attachments + point.attachments.length > PROVIDER_SEND_TURN_MAX_ATTACHMENTS) {
    return REWIND_REFUSALS.noRoom;
  }
  return null;
}

/** The prompt after what the composer already holds. */
export function promptAfter(current: string, prompt: string): string {
  const added = prompt.trim();
  if (added === "") return current;
  return current === "" ? added : `${current}\n\n${added}`;
}
