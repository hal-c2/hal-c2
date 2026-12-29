// Opening or closing part of a timeline row leaves that row where the user has it on screen,
// whatever else changes height in the same update. The row is named by its key, never by a
// line count; Timeline.qml keeps it in place until its new height is laid out.
import type { TimelineItem } from "./timelineState.ts";

/**
 * What a user opens and closes in the timeline, and whether its row is kept in place from the
 * very end of the thread too. A turn's heading is, with the work opening below it; anything
 * else opened at the end leaves the end in view.
 */
const OPENS: Readonly<Record<string, boolean>> = {
  "timeline.fold.toggle": true,
  "timeline.workGroup.toggle": false,
  "timeline.message.toggle": false,
  "timeline.files.toggleDir": false,
  "timeline.files.toggleAll": false,
  "command.toggle": false,
  "reasoning.toggle": false,
};

export interface HeldRow {
  readonly key: string;
  /** Kept in place also when the user is at the end of the thread. */
  readonly fromEnd: boolean;
}

/** The row `action` opens or closes part of; null when it is no such action, or no row has it. */
export function heldRow(
  items: ReadonlyArray<Pick<TimelineItem, "key" | "lines">>,
  action: string,
  payload: unknown,
): HeldRow | null {
  const fromEnd = OPENS[action];
  if (fromEnd === undefined) return null;
  const item = items.find(({ lines }) =>
    lines.some((line) =>
      [line, line.right, ...(line.parts ?? [])].some(
        (part) => part?.action === action && Bun.deepEquals(part.payload, payload),
      ),
    ),
  );
  return item ? { key: item.key, fromEnd } : null;
}
