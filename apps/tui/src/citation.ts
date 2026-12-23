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

const CITATION_LINK =
  /\[Assistant quote\]\((?:hal-c2|t3)-citation:\/\/v1\/([^/\s)?]+)\/([^/\s)?]+)\/([^/\s)?]+)\?([^\s)]+)\)/g;

const citationOfLink = (match: RegExpMatchArray): AssistantCitation | null => {
  const query = new URLSearchParams(match[4]);
  const text = query.get("text") ?? "";
  if (text.trim() === "" || text.length > ASSISTANT_CITATION_MAX_TEXT_LENGTH) return null;
  const comment = query.get("comment");
  try {
    return {
      version: 1,
      environmentId: decodeURIComponent(match[1]!),
      threadId: decodeURIComponent(match[2]!),
      messageId: decodeURIComponent(match[3]!),
      text,
      start: Number(query.get("start") ?? 0),
      end: Number(query.get("end") ?? 0),
      prefix: query.get("prefix") ?? "",
      suffix: query.get("suffix") ?? "",
      ...(comment ? { comment } : {}),
    } as AssistantCitation;
  } catch {
    return null;
  }
};

/**
 * A sent message apart from its quotes: the words the user wrote, with `❝` where a quote sat
 * inside a sentence, and the quotes in order.
 */
export function splitCitations(message: string): {
  readonly words: string;
  readonly citations: ReadonlyArray<AssistantCitation>;
} {
  const citations: AssistantCitation[] = [];
  if (!message.includes("-citation://v1/")) return { words: message, citations };
  const words = message.replace(CITATION_LINK, (link: string, ...groups: unknown[]) => {
    const citation = citationOfLink([link, ...groups] as unknown as RegExpMatchArray);
    if (!citation) return link;
    citations.push(citation);
    const at = groups.at(-2) as number;
    const before = message.slice(message.lastIndexOf("\n", at - 1) + 1, at);
    const after = message.slice(at + link.length).split("\n", 1)[0]!;
    return before.trim() === "" && after.trim() === "" ? "" : "❝";
  });
  return { words: words.replace(/\n{3,}/g, "\n\n").trim(), citations };
}

/** Text as a quote is looked for in it: layout (wrapping, indentation) does not count. */
const squash = (text: string) => text.replace(/\s+/g, "");

export interface CitedPlace {
  /** The quoted text without its whitespace, and which of its occurrences in the reply. */
  readonly needle: string;
  readonly nth: number;
}

/**
 * Where a citation's text is in a reply as it reads now (`renderedReply`), or null when it
 * is gone, or is there more than once and the words around it do not tell which.
 */
export function locateCitation(rendered: string, citation: AssistantCitation): CitedPlace | null {
  const reply = squash(rendered);
  const needle = squash(citation.text);
  const found: number[] = [];
  const first = needle === "" ? -1 : reply.indexOf(needle);
  for (let at = first; at >= 0; at = reply.indexOf(needle, at + 1)) {
    found.push(at);
  }
  if (found.length === 1) return { needle, nth: 0 };
  const fitting = found.flatMap((at, nth) =>
    reply.slice(0, at).endsWith(squash(citation.prefix)) &&
    reply.slice(at + needle.length).startsWith(squash(citation.suffix))
      ? [nth]
      : [],
  );
  return fitting.length === 1 ? { needle, nth: fitting[0]! } : null;
}
