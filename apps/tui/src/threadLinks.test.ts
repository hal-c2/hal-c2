import { describe, expect, it } from "bun:test";

import { parseThreadLink } from "./threadLinks.ts";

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
