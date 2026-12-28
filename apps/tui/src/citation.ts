import {
  ASSISTANT_CITATION_CONTEXT_LENGTH,
  ASSISTANT_CITATION_MAX_TEXT_LENGTH,
  type AssistantCitation,
} from "@hal-c2/contracts";

import { LAYOUT, markdownLines, plainText } from "./host/styledText.ts";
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

/**
 * A sent message as text to paste elsewhere: the words, then each quote once as a Markdown
 * quote with the user's comment under it.
 */
export function writtenOut(message: string): string {
  const { words, citations } = splitCitations(message);
  if (citations.length === 0) return message;
  const quotes = citations.flatMap(({ text, comment }) => [
    text.trim().replace(/^/gm, "> "),
    comment?.trim() ?? "",
  ]);
  return [words, ...quotes].filter(Boolean).join("\n\n");
}

/** The quotes of a paragraph that holds nothing else, or null when it holds anything more. */
export function onlyCitations(paragraph: string): ReadonlyArray<AssistantCitation> | null {
  const citations = [...paragraph.matchAll(CITATION_LINK)].map(citationOfLink);
  if (citations.length === 0 || paragraph.replace(CITATION_LINK, "").trim() !== "") return null;
  return citations.every((citation) => citation !== null) ? citations : null;
}

/** Text as a quote is looked for in it: without its layout. */
const squash = (text: string) => text.split(LAYOUT).join("");

/**
 * What the timeline draws between two lines of a reply that another client's quote of them
 * leaves out: list and task markers.
 */
const DRAWN_BETWEEN = String.raw`(?:[-*+•]|\d+[.)]|\[[xX]?\])*`;

export interface CitedPlace {
  /** The quoted text as drawn, without its layout, and which of its occurrences in the reply. */
  readonly needle: string;
  readonly nth: number;
}

/**
 * Where a citation's text is in a reply as it reads now (`renderedReply`), or null when it
 * is gone, or is there more than once and the words around it do not tell which.
 */
export function locateCitation(rendered: string, citation: AssistantCitation): CitedPlace | null {
  const reply = squash(rendered);
  const lines = citation.text.split("\n").map(squash).filter(Boolean);
  if (lines.length === 0) return null;
  const quoted = lines.map((line) => line.replace(/[\\^$.*+?()[\]{}|]/g, "\\$&"));
  // A lookahead, so occurrences that overlap are all found.
  const found = [...reply.matchAll(new RegExp(`(?=(${quoted.join(DRAWN_BETWEEN)}))`, "g"))].map(
    (match) => ({ at: match.index, needle: match[1]! }),
  );
  const fitting =
    found.length === 1
      ? found
      : found.filter(
          ({ at, needle }) =>
            reply.slice(0, at).endsWith(squash(citation.prefix)) &&
            reply.slice(at + needle.length).startsWith(squash(citation.suffix)),
        );
  if (fitting.length !== 1) return null;
  const { at, needle } = fitting[0]!;
  let nth = 0;
  for (let i = reply.indexOf(needle); i < at; i = reply.indexOf(needle, i + 1)) nth += 1;
  return { needle, nth };
}
