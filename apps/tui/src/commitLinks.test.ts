import { describe, expect, it } from "bun:test";

import { mayNameCommit } from "./commitLinks.ts";

describe("mayNameCommit", () => {
  it.each([
    "https://github.com/acme/shop/commit/a1b2c3d",
    "https://git.acme.dev/acme/shop/-/commit/A1B2C3D#L1",
    "https://gitlab.com/acme/shop/-/merge_requests/4/diffs?commit_id=a1b2c3d&view=inline",
    "https://github.com/acme/shop/pull/12/commits/8f3c2a1b9d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a",
  ])("asks the MC about %s", (url) => expect(mayNameCommit(url)).toBe(true));

  it.each([
    "https://github.com/acme/shop/pull/12",
    "https://github.com/acme/shop/commits/main",
    "https://example.com/deadbeefs",
    "hal-c2://thread/env/a1b2c3d",
    "docs/a1b2c3d",
    `https://example.com/${"x".repeat(5000)}/a1b2c3d`,
  ])("leaves %s to the terminal", (url) => expect(mayNameCommit(url)).toBe(false));
});
