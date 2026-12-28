import { ASSISTANT_CITATION_CONTEXT_LENGTH, type AssistantCitation } from "@hal-c2/contracts";

import { oneLine, plainLines, wrapCells } from "../format.ts";
import type { Palette } from "../theme.ts";
import { chunk, styled, wrapChunks, type MarkdownLine, type StyledText } from "./styledText.ts";
import { proseChunks, readsRtl } from "./textDirection.ts";

// A quote in a sent message: the passage in the words around it, and the user's comment under
// it. What does not fit is read in the opened quote.

const PASSAGE_ROWS = 4;
const COMMENT_ROWS = 8;
const MARK = "❝ ";
const INDENT = "  ";

const parts = (citation: AssistantCitation) => {
  const flat = (text: string) => oneLine(plainLines(text));
  // Words as long as a quote may carry were cut there, and more came before or after them.
  const cut = (text: string) => (text.length >= ASSISTANT_CITATION_CONTEXT_LENGTH ? "…" : "");
  return {
    before: cut(citation.prefix) + flat(citation.prefix).trimStart(),
    passage: `“${flat(citation.text).trim()}”`,
    after: flat(citation.suffix).trimEnd() + cut(citation.suffix),
    comment: plainLines(citation.comment ?? "").trim(),
  };
};

/** The cells a quote takes when none of its lines wraps. */
export function quoteWidth(citation: AssistantCitation): number {
  const { before, passage, after, comment } = parts(citation);
  return (
    INDENT.length +
    Math.max(
      Bun.stringWidth(before + passage + after),
      ...comment.split("\n").map((row) => Bun.stringWidth(row)),
    )
  );
}

/** The rows of a quote; the passage and the comment each read in their own direction. */
export function quoteLines(
  citation: AssistantCitation,
  width: number,
  palette: Palette,
): MarkdownLine[] {
  const { before, passage, after, comment } = parts(citation);
  const room = Math.max(1, width - INDENT.length);
  const dim = { fg: palette.dim };
  const quoted = wrapChunks(
    [chunk(before, dim), chunk(passage, { fg: palette.text }), chunk(after, dim)],
    room,
  );
  const said = comment === "" ? [] : wrapCells(comment, room, COMMENT_ROWS);
  const more = styled(chunk(`${INDENT}…`, dim));
  const reading = (words: string, rows: StyledText[]) => {
    const rtl = readsRtl(proseChunks(words));
    return rows.map((text) => ({ text, rtl }));
  };
  return [
    ...reading(citation.text, [
      ...quoted
        .slice(0, PASSAGE_ROWS)
        .map((row, index) => styled(chunk(index === 0 ? MARK : INDENT, dim), ...row)),
      ...(quoted.length > PASSAGE_ROWS ? [more] : []),
    ]),
    ...reading(comment, [
      ...said
        .slice(0, COMMENT_ROWS)
        .map((row) => styled(chunk(INDENT), chunk(row, { fg: palette.text }))),
      ...(said.length > COMMENT_ROWS ? [more] : []),
    ]),
  ];
}
