// Which of a turn's items belong to which fold. A settled turn folds its work, and each
// message the user steered it with splits that work: the first fold holds what ran before
// the first steer, and each later one what ran after its steer. Every client surface that
// folds (the rows, a jump into a fold, the images behind one) reads this one answer.

export interface TurnItem {
  readonly id: string;
  readonly turnId: string | null;
  /**
   * The message that asked for a turn, one sent into it while it ran, the agent's own (a
   * progress note or its answer), anything else it did, or a mark that the thread's history
   * was handed to its agent, which is no work of the turn: it neither folds nor starts a fold.
   */
  readonly by: "user" | "steer" | "agent" | "work" | "handoff";
  /** It is shown after the turn settles too: an error, a notice, a subagent still at work. */
  readonly stays: boolean;
}

/** The part of a turn between two steers, or all of a turn nothing steered. */
export interface TurnSegment<T extends TurnItem> {
  /** The steer it follows; null for the work the turn began with. */
  readonly steer: T | null;
  readonly items: ReadonlyArray<T>;
  /** What folds away, in order. */
  readonly hidden: ReadonlyArray<T>;
  /** The item its row stands before. */
  readonly anchorId: string;
}

export interface TurnWork<T extends TurnItem> {
  readonly turnId: string;
  /** The message the turn answers. */
  readonly startedBy: T | null;
  /** The turn's last reply. */
  readonly answer: T | null;
  readonly segments: ReadonlyArray<TurnSegment<T>>;
}

interface OpenSegment<T> {
  readonly steer: T | null;
  readonly items: T[];
  readonly anchorId: string;
}

/**
 * Every turn's work, in one pass over `ordered` (the timeline's items, oldest first).
 * `partialTurnId` is the turn the loaded history starts inside: work of it precedes what
 * is loaded, so a steer splits it even when it is the first thing loaded.
 *
 * What stays in view: the turn's answer, and a reply a steer arrived during (the last
 * thing the agent did before it), which is an answer cut short rather than a progress
 * note. A steer sent before any work, or straight after another, splits nothing.
 */
export function splitTurns<T extends TurnItem>(
  ordered: ReadonlyArray<T>,
  partialTurnId: string | null = null,
): Map<string, TurnWork<T>> {
  interface Open {
    readonly startedBy: T | null;
    answer: T | null;
    readonly segments: OpenSegment<T>[];
    steer: T | null;
  }
  const open = new Map<string, Open>();
  let asked: T | null = null;
  for (const item of ordered) {
    if (item.by === "handoff") continue;
    if (item.by === "user") {
      asked = item;
      continue;
    }
    if (item.by === "steer") {
      const turn = item.turnId === null ? undefined : open.get(item.turnId);
      if (turn) turn.steer = item;
      else if (item.turnId !== null && item.turnId === partialTurnId) {
        open.set(item.turnId, {
          startedBy: asked,
          answer: null,
          segments: [{ steer: null, items: [], anchorId: item.id }],
          steer: item,
        });
        asked = null;
      } else if (asked === null || asked.turnId !== item.turnId) asked = item;
      continue;
    }
    if (item.turnId === null) continue;
    let turn = open.get(item.turnId);
    if (!turn) {
      turn = { startedBy: asked, answer: null, segments: [], steer: null };
      asked = null;
      open.set(item.turnId, turn);
    }
    if (turn.steer || turn.segments.length === 0) {
      turn.segments.push({ steer: turn.steer, items: [], anchorId: item.id });
      turn.steer = null;
    }
    turn.segments.at(-1)!.items.push(item);
    if (item.by === "agent") turn.answer = item;
  }

  const turns = new Map<string, TurnWork<T>>();
  for (const [turnId, { startedBy, answer, segments, steer }] of open) {
    turns.set(turnId, {
      turnId,
      startedBy,
      answer,
      segments: segments.map((segment, index): TurnSegment<T> => {
        const last = segment.items.at(-1);
        const steeredHere = index < segments.length - 1 || steer !== null;
        const cutShort = steeredHere && last?.by === "agent" ? last : null;
        return {
          ...segment,
          hidden: segment.items.filter(
            (item) => !item.stays && item !== answer && item !== cutShort,
          ),
        };
      }),
    });
  }
  return turns;
}
