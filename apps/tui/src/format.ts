// Small text-formatting helpers shared across the TUI: pure, render-agnostic
// string utilities.

const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });

/**
 * The longest start of `text` that fits in `width` display columns (not code
 * units — CJK and emoji occupy two columns), never splitting a character.
 */
export function clipCells(text: string, width: number): string {
  if (Bun.stringWidth(text) <= width) return text;
  let fitted = "";
  let used = 0;
  for (const { segment } of graphemes.segment(text)) {
    const segmentWidth = Bun.stringWidth(segment);
    if (used + segmentWidth > width) break;
    fitted += segment;
    used += segmentWidth;
  }
  return fitted;
}

/** Truncate to `width` display columns with a trailing ellipsis. */
export function clip(text: string, width: number): string {
  if (width <= 0) return "";
  if (Bun.stringWidth(text) <= width) return text;
  return `${clipCells(text, width - 1)}…`;
}

/** Truncate then right-pad so a fixed trailing segment sits at the right edge. */
export function padClip(text: string, width: number): string {
  const clipped = clip(text, width);
  return clipped + " ".repeat(Math.max(0, width - Bun.stringWidth(clipped)));
}
