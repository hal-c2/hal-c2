// What the agent thought, in the box its timeline row opens into: a few rows that scroll by
// themselves, so a long thought neither buries the thread nor runs away while it is written.
import { wrapCells } from "../format.ts";
import type { Palette } from "../theme.ts";
import type { WorkLogEntry } from "../worklog.ts";
import {
  type CodeColouring,
  markdownBlockLines,
  plainText,
  type StyledText,
} from "./styledText.ts";

/** Most rows the box takes; a longer thought scrolls inside it. */
export const THOUGHT_BOX_ROWS = 10;

export interface ThoughtBox {
  readonly id: string;
  readonly lines: ReadonlyArray<{ readonly text: StyledText; readonly rtl?: boolean }>;
  /** The rows it takes in the timeline. */
  readonly rows: number;
  /** The cells a row of it has. */
  readonly width: number;
  /** It is still being written: the newest text stays in view until the user scrolls up. */
  readonly follows: boolean;
}

/** The thought of a reasoning entry in words; null when the provider gave none. */
export const thoughtOf = ({ item }: WorkLogEntry): string | null =>
  item?.type === "reasoning" && typeof item.text === "string" && item.text.trim() !== ""
    ? item.text
    : null;

export function thoughtBox(
  id: string,
  thought: string,
  follows: boolean,
  width: number,
  palette: Palette,
  colours?: CodeColouring,
): ThoughtBox {
  const lines = markdownBlockLines(thought, palette, width, false, undefined, colours).map(
    ({ text, rtl }) => ({ text, ...(rtl && { rtl }) }),
  );
  let rows = 0;
  for (const { text } of lines) {
    if (rows >= THOUGHT_BOX_ROWS) break;
    rows += Math.max(1, wrapCells(plainText(text), width, THOUGHT_BOX_ROWS).length);
  }
  return { id, lines, rows: Math.min(THOUGHT_BOX_ROWS, rows), width, follows };
}
