// The pending question above its options, drawn as a message is: Markdown whose links, files and
// threads open the same way (`TimelineLine.qml` finds what a click hit).
import type { Palette } from "../theme.ts";
import { linkifyTimelineUrls } from "../timelineLinks.ts";
import { chunk, markdownBlockLines, plainText, wrapChunks } from "./styledText.ts";
import { textLine, type TimelineLine } from "./timelineState.ts";

/** Rows of a question shown above its options. */
export const QUESTION_ROWS = 8;

export interface QuestionLines {
  readonly lines: ReadonlyArray<TimelineLine>;
  /** The cells the lines are drawn in. */
  readonly width: number;
  /** The rows they take at that width. */
  readonly rows: number;
}

/**
 * A question on at most `most` rows of `width` cells, its line breaks kept; one with more
 * to say ends in an ellipsis. On a card that reads right to left (`rtl`) it takes no more cells
 * than its widest row, so it stands on the right whichever way it reads itself.
 */
export function questionLines(
  question: string,
  width: number,
  rtl: boolean,
  palette: Palette,
  most = QUESTION_ROWS,
  commitDiffs = false,
): QuestionLines {
  const lines: TimelineLine[] = [];
  let widest = 1;
  let left = most;
  let cut = false;
  const blocks = markdownBlockLines(linkifyTimelineUrls(question.trimEnd()), palette, width);
  for (const [at, block] of blocks.entries()) {
    const wrapped = wrapChunks(block.text.chunks, width);
    // A line that fits is drawn as it is: code keeps its spaces.
    const rows = wrapped.length > 1 ? wrapped : [block.text.chunks];
    for (const chunks of rows.slice(0, left))
      widest = Math.max(widest, Bun.stringWidth(plainText({ chunks: [...chunks] })));
    cut = rows.length > left || (rows.length === left && at < blocks.length - 1);
    if (cut) {
      const [last = []] = wrapChunks(rows[left - 1]!, width - 2);
      const shown = [...rows.slice(0, left - 1), [...last, chunk(" …", { fg: palette.dim })]];
      lines.push(
        ...shown.map((chunks) =>
          textLine({ ...block, text: { chunks: [...chunks] } }, commitDiffs),
        ),
      );
      left = 0;
      break;
    }
    lines.push(textLine(block, commitDiffs));
    left -= rows.length;
  }
  return {
    lines,
    width: rtl ? Math.min(width, widest + (cut ? 2 : 0)) : width,
    rows: most - left,
  };
}
