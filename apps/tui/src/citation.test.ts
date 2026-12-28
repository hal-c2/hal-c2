import { describe, expect, it } from "bun:test";

import {
  citationOf,
  formatAssistantCitationLink,
  renderedReply,
  replyParts,
  locateCitation,
  splitCitations,
  writtenOut,
} from "./citation.ts";
import { findQuote, highlightSpan, markdownLines, plainText } from "./host/styledText.ts";
import { THEME } from "./theme.ts";

describe("replyParts", () => {
  it("splits paragraphs and sentences, with their offsets in the reply", () => {
    const reply = "Tax is per line. Then it is added.\n\nDone";
    const parts = replyParts(reply);
    expect(parts.map((part) => part.text)).toEqual([
      "Tax is per line.",
      "Then it is added.",
      "Done",
    ]);
    for (const part of parts) expect(reply.slice(part.start, part.end)).toBe(part.text);
  });
});

describe("formatAssistantCitationLink", () => {
  it("writes the link the MC reads, spaces as + and the comment last", () => {
    const reply = "Tax is per line.";
    const [part] = replyParts(reply);
    const citation = {
      ...citationOf({ environmentId: "e 1", threadId: "t", messageId: "m" }, reply, part!),
      comment: "why & how",
    };
    expect(formatAssistantCitationLink(citation)).toBe(
      "[Assistant quote](hal-c2-citation://v1/e%201/t/m?text=Tax+is+per+line.&start=0&end=16&prefix=&suffix=&comment=why+%26+how)",
    );
  });
});

describe("a quote of a Markdown reply", () => {
  const markdown = "Use **bold** text. Then more.\n\n- first item\n- second item";

  it("takes its offsets and context from the text the timeline draws, not the Markdown", () => {
    const rendered = renderedReply(markdown);
    expect(rendered).toBe("Use bold text. Then more.\n\n- first item\n- second item");
    const parts = replyParts(rendered);
    expect(parts.map((part) => part.text)).toEqual([
      "Use bold text.",
      "Then more.",
      "- first item",
      "- second item",
    ]);
    const where = { environmentId: "e", threadId: "t", messageId: "m" };
    const citation = citationOf(where, rendered, parts[2]!);
    expect(rendered.slice(citation.start, citation.end)).toBe("- first item");
    expect(citation).toMatchObject({
      text: "- first item",
      prefix: "Use bold text. Then more.\n\n",
    });
    expect(citation.suffix).toBe("\n- second item");
    // The Markdown puts the same words elsewhere: offsets taken from it would miss.
    expect(markdown.slice(citation.start, citation.end)).not.toBe(citation.text);
  });
});

describe("a sent message's quotes", () => {
  const link =
    "[Assistant quote](hal-c2-citation://v1/env/t1/m1?text=slow+query&start=0&end=10&prefix=&suffix=&comment=Why%3F)";

  it("are taken out of the words, leaving a mark where one sat in a sentence", () => {
    const { words, citations } = splitCitations(`Look at ${link} again.\n\n${link}`);
    expect(words).toBe("Look at ❝ again.");
    expect(citations.map((entry) => [entry.text, entry.comment])).toEqual([
      ["slow query", "Why?"],
      ["slow query", "Why?"],
    ]);
  });

  it("are found in a reply only where the place is certain", () => {
    const [citation] = splitCitations(link).citations;
    expect(locateCitation("A slow\n  query here.", citation!)).toEqual({
      needle: "slowquery",
      nth: 0,
    });
    expect(locateCitation("A quick one.", citation!)).toBeNull();
    expect(locateCitation("slow query, slow query", citation!)).toBeNull();
    expect(
      locateCitation("slow query, slow query", { ...citation!, prefix: "slow query, " } as never),
    ).toEqual({ needle: "slowquery", nth: 1 });
  });

  it("are found across list items and table cells, whose markers another client leaves out", () => {
    const markdown =
      "- first item\n- second item\n\n1. one\n2. two\n\n- [x] done\n- [ ] open\n\n| a | b |\n|---|---|\n| 1 | 2 |";
    const [citation] = splitCitations(link).citations;
    const drawn = markdownLines(markdown, THEME, 40);
    const marked = (text: string) => {
      const place = locateCitation(renderedReply(markdown), { ...citation!, text });
      const span = place && findQuote(drawn.map(plainText), place.needle, place.nth);
      return (
        span &&
        drawn
          .map((line, index) => highlightSpan(line, index, span, THEME.selectedBg))
          .map((line) =>
            line.chunks
              .filter((part) => part.bg === THEME.selectedBg)
              .map((part) => part.text)
              .join(""),
          )
          .join(" ")
          .replace(/[\s\u2500-\u257f]+/g, " ")
          .trim()
      );
    };
    expect(marked("first item\nsecond item")).toBe("first item - second item");
    expect(marked("one\ntwo")).toBe("one 2. two");
    expect(marked("done\nopen")).toBe("done - [ ] open");
    expect(marked("a\nb\n1\n2")).toBe("a b 1 2");
    expect(marked("first item\none")).toBeNull();
  });
});

describe("writtenOut", () => {
  const reply = "Tax is per line.\nThen it is added.";
  const where = { environmentId: "e", threadId: "t", messageId: "m" };
  const link = (comment?: string) =>
    formatAssistantCitationLink({
      ...citationOf(where, reply, { text: reply, start: 0, end: reply.length } as never),
      ...(comment ? { comment } : {}),
    });

  it("writes each quote once after the words, with its comment under it", () => {
    expect(writtenOut(`Look\n\n${link("why?")}\n\n${link()}`)).toBe(
      "Look\n\n> Tax is per line.\n> Then it is added.\n\nwhy?\n\n> Tax is per line.\n> Then it is added.",
    );
  });

  it("leaves a message without quotes as it is", () => {
    expect(writtenOut(" Look \n")).toBe(" Look \n");
  });
});
