// The comments of a page as threads: a comment, then what answers it. An agent asked from a
// comment answers there, so its words are read in whole, where the question is.

import type { SpaceComment, SpaceCommentId, SpacePageAgent } from "@hal-c2/contracts";

import { oneLine, wrapCells } from "../format.ts";
import { agentWait, type SpaceThread } from "./spaceAgentLine.ts";

/** The most lines a comment takes on the page; copying it takes all of it. */
const LINES_MOST = 12;

export interface ThreadComment {
  readonly comment: SpaceComment;
  /** It answers the comment above it, whose thread it is in. */
  readonly answer: boolean;
}

/**
 * `comments`, each followed by its answers, both in the order given. An answer whose first
 * comment is not among them stands on its own: nothing said is left out.
 */
export function commentThreads(comments: ReadonlyArray<SpaceComment>): ThreadComment[] {
  const firsts = new Set<SpaceCommentId>(
    comments.flatMap((comment) => (comment.replyTo ? [] : [comment.id])),
  );
  const firstOf = (comment: SpaceComment) =>
    comment.replyTo && firsts.has(comment.replyTo) ? comment.replyTo : null;
  const answers = Map.groupBy(comments, firstOf);
  return (answers.get(null) ?? []).flatMap((comment) => [
    { comment, answer: false },
    ...(answers.get(comment.id) ?? []).map((answer) => ({ comment: answer, answer: true })),
  ]);
}

/** What the comment that asked says while its agent is at work: "" once it has ended. */
export function askedNote(
  comment: SpaceComment,
  agent: SpacePageAgent | undefined,
  threads: ReadonlyArray<SpaceThread>,
): string {
  if (agent?.commentId !== comment.id) return "";
  if (agent.status === "stopping") return " · stopping the agent…";
  if (agent.status !== "running") return "";
  return agentWait(agent, threads) ? " · the agent waits for you" : " · an agent is on it";
}

/** A comment's lines behind `lead`, `note` after the last one, none wider than `width`. */
export function commentLines(options: {
  readonly comment: SpaceComment;
  readonly answer: boolean;
  /** Who said it, when it was not the user. */
  readonly author: string | null;
  readonly note: string;
  /** Starts the first line: the selection's marker, two cells wide. */
  readonly marker: string;
  readonly width: number;
}): string[] {
  const { comment, answer, author, note } = options;
  const resolved = comment.resolvedAt !== null;
  const lead = answer ? "    ↳ " : "  ┊ ";
  const said = `${resolved ? "✓ " : ""}${author === null ? "" : `${oneLine(author)}: `}${comment.body}${resolved ? " (resolved)" : ""}${note}`;
  const width = Math.max(8, options.width - 2 - lead.length);
  const lines = wrapCells(said, width, LINES_MOST);
  const shown = lines.slice(0, LINES_MOST);
  if (lines.length > shown.length) shown.push(...wrapCells(`… w copies all of it${note}`, width));
  const under = answer ? " ".repeat(lead.length) : lead;
  return shown.map((line, index) =>
    index === 0 ? `${options.marker}${lead}${line}` : `  ${under}${line}`,
  );
}
