import { describe, expect, it } from "bun:test";

import { parseThreadLink, parseThreadReference, threadReference } from "./threadLinks.ts";

describe("parseThreadLink", () => {
  it("reads the environment and the thread, in either spelling", () => {
    expect(parseThreadLink("hal-c2://thread/env-laptop/t-1")).toEqual({
      environmentId: "env-laptop",
      threadId: "t-1",
    });
    expect(parseThreadLink("hal-c2://threads/env-laptop/t-1")?.threadId).toBe("t-1");
  });

  it("reads a link of the old form without an environment", () => {
    expect(parseThreadLink("hal-c2://thread/t-1")).toEqual({ environmentId: "", threadId: "t-1" });
  });

  it("decodes a percent-encoded id", () => {
    expect(parseThreadLink("hal-c2://thread/env/t%3A2")?.threadId).toBe("t:2");
  });

  it("is no thread link for anything else", () => {
    for (const url of [
      "https://example.com/thread/a/b",
      "hal-c2://new?prompt=hi",
      "hal-c2://thread/",
      "hal-c2://thread/a/b/c",
      "hal-c2://thread/env/t-1?prompt=hi",
      "hal-c2://thread/env/%E0%A4%A",
    ]) {
      expect(parseThreadLink(url)).toBeNull();
    }
  });
});

describe("threadReference", () => {
  it("reads back as the thread, whatever its title holds", () => {
    for (const title of [
      "Tidy logs",
      "a](https://evil.example) [b",
      "two\nlines \\ \u001b[31mred",
      "",
    ]) {
      const text = threadReference(title, "env", "t-1");
      expect(text).not.toMatch(/\p{Cc}/u);
      expect(parseThreadReference(`${text}\n`)).toEqual({ environmentId: "env", threadId: "t-1" });
    }
  });

  it("is a reference and nothing else, on a named environment", () => {
    for (const text of [
      "hal-c2://thread/env/t-1",
      "see [Tidy logs](hal-c2://thread/env/t-1)",
      "[a](hal-c2://thread/env/t-1) [b](hal-c2://thread/env/t-2)",
      "[Tidy logs](hal-c2://thread/t-1)",
      "[Tidy logs](https://example.com/thread/env/t-1)",
    ]) {
      expect(parseThreadReference(text)).toBeNull();
    }
  });
});
