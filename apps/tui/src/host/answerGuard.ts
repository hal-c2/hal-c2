/** How long after a request ended the keys answer nothing: a second press was meant for that one. */
export const ANSWER_GAP_MS = 400;

/**
 * Keeps the answer meant for one request off the next. The answer keys act on whichever
 * request is shown, and that changes by itself: the user's own answer ends it, another client
 * answers it, the agent stops. A press right after that was made at the request that was there.
 */
export function createAnswerGuard(nowMs: () => number) {
  /** The request the keys answer, and since when they answer nothing. */
  let pointed: string | null = null;
  let endedAt = Number.NEGATIVE_INFINITY;
  let heldFrom = Number.NEGATIVE_INFINITY;
  // The clock is the wall's, which can be set back: then nothing is recent.
  const recent = (since: number) => {
    const elapsed = nowMs() - since;
    return elapsed >= 0 && elapsed < ANSWER_GAP_MS;
  };
  return {
    /** The request shown now, after news from the MC. */
    shows: (requestId: string | null) => {
      if (requestId === pointed) return;
      if (pointed !== null) endedAt = nowMs();
      pointed = requestId;
      // The next can come a moment after the last one went.
      if (requestId !== null && recent(endedAt)) heldFrom = nowMs();
    },
    /** The user chose the request shown, or another thread: there is nothing to mistake it for. */
    chose: (requestId: string | null) => {
      pointed = requestId;
      endedAt = Number.NEGATIVE_INFINITY;
      heldFrom = Number.NEGATIVE_INFINITY;
    },
    /** Whether an answer given now may have been meant for the request before. */
    holds: () => pointed !== null && recent(heldFrom),
  };
}

export type AnswerGuard = ReturnType<typeof createAnswerGuard>;
