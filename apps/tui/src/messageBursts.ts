import { sentByOther } from "./sentByOthers.ts";
import type { TimelineRow } from "./timeline.ts";

// Messages the user sent back to back, with nothing between them, read as one thought: they
// stand close together, and say once how they reached the agent.

type Message = Extract<TimelineRow, { readonly kind: "message" }>["message"];

export interface Burst {
  /** The message right before this one, when the user sent both back to back. */
  readonly after: Message | null;
  /** Another one follows. */
  readonly continues: boolean;
}

const ALONE: Burst = { after: null, continues: false };

/** The user's own message, gone out. One in the queue has its own place and controls. */
function ownMessage(row: TimelineRow | undefined): Message | null {
  if (row?.kind !== "message" || row.message.role !== "user" || sentByOther(row.message)) {
    return null;
  }
  const { queued, outgoing, sentByHalC2, senderThreadId } = row.message as {
    readonly queued?: unknown;
    readonly outgoing?: unknown;
    readonly sentByHalC2?: boolean;
    readonly senderThreadId?: string;
  };
  return queued || outgoing || sentByHalC2 || senderThreadId ? null : row.message;
}

/** Where the row at `index` stands among the user's messages around it. */
export function burstAt(rows: ReadonlyArray<TimelineRow>, index: number): Burst {
  const joins = (at: number): Message | null => {
    const [before, message] = [ownMessage(rows[at - 1]), ownMessage(rows[at])];
    // A new session stands between them with a line of its own.
    const parted = (message as { readonly startsSession?: boolean } | null)?.startsSession;
    return message && !parted ? before : null;
  };
  const after = joins(index);
  const continues = joins(index + 1) !== null;
  return after || continues ? { after, continues } : ALONE;
}
