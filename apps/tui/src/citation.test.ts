import { describe, expect, it } from "bun:test";

import { citationOf, formatAssistantCitationLink, renderedReply, replyParts } from "./citation.ts";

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
