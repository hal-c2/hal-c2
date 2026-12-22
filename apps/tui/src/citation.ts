import {
  ASSISTANT_CITATION_CONTEXT_LENGTH,
  ASSISTANT_CITATION_MAX_TEXT_LENGTH,
  type AssistantCitation,
} from "@hal-c2/contracts";

import { markdownLines, plainText } from "./host/styledText.ts";
import { THEME } from "./theme.ts";

/** All but `A-Za-z0-9-._~` as %XX of its UTF-8, as the desktop writes it. */
const encode = (value: string) =>
  encodeURIComponent(value).replace(
    /[!'()*]/g,
    (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`,
  );

/**
 * A quote of a reply as the link the message carries
 * (`[Assistant quote](hal-c2-citation://v1/<environment>/<thread>/<message>?text=...)`);
 * the MC reads it back for the provider.
 */
export function formatAssistantCitationLink(citation: AssistantCitation): string {
  const path = [citation.environmentId, citation.threadId, citation.messageId].map(encode);
  const query = (
    [
      ["text", citation.text],
      ["start", String(citation.start)],
      ["end", String(citation.end)],
      ["prefix", citation.prefix],
      ["suffix", citation.suffix],
      ...(citation.comment === undefined ? [] : [["comment", citation.comment]]),
    ] as const
  ).map(([key, value]) => `${key}=${encode(value).replaceAll("%20", "+")}`);
  return `[Assistant quote](hal-c2-citation://v1/${path.join("/")}?${query.join("&")})`;
}

/** Wide enough that no line of a reply wraps, so offsets do not depend on the terminal. */
const UNWRAPPED = 2_000;

/**
 * A reply as the timeline draws it, lines joined by newlines: emphasis, links and fences
 * are gone, list markers stay. The contract's offsets are into this text, not the Markdown.
 */
export function renderedReply(markdown: string): string {
  return markdownLines(markdown, THEME, UNWRAPPED).map(plainText).join("\n");
}

export interface ReplyPart {
  readonly text: string;
  /** UTF-16 offsets into the reply's rendered text (`renderedReply`). */
  readonly start: number;
  readonly end: number;
}

/**
 * The sentences of a reply's rendered text a user can quote, in order: each paragraph's
 * sentences, with the offsets they sit at. Parts that are blank or too long to cite are left out.
 */
export function replyParts(text: string): ReplyPart[] {
  const parts: ReplyPart[] = [];
  for (const sentence of text.matchAll(/[^\n]+?(?:[.!?…:]+(?=\s|$)|(?=\n)|$)/g)) {
    const raw = sentence[0];
    const lead = raw.length - raw.trimStart().length;
    const body = raw.trim();
    if (body.length === 0 || body.length > ASSISTANT_CITATION_MAX_TEXT_LENGTH) continue;
    const start = sentence.index + lead;
    parts.push({ text: body, start, end: start + body.length });
  }
  return parts;
}

/** The quote of one part of a reply, with the words around it that tell its place. */
export function citationOf(
  where: {
    readonly environmentId: string;
    readonly threadId: string;
    readonly messageId: string;
  },
  reply: string,
  part: ReplyPart,
): AssistantCitation {
  return {
    version: 1,
    ...where,
    text: part.text,
    start: part.start,
    end: part.end,
    prefix: reply.slice(Math.max(0, part.start - ASSISTANT_CITATION_CONTEXT_LENGTH), part.start),
    suffix: reply.slice(part.end, part.end + ASSISTANT_CITATION_CONTEXT_LENGTH),
  } as AssistantCitation;
}
