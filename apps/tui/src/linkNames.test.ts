import { describe, expect, test } from "bun:test";

import { sigil } from "./linkNames.ts";

describe("sigil", () => {
  test("writes a merge request on any GitLab with !", () => {
    expect(sigil("https://git.acme.dev/acme/app/-/merge_requests/12")).toBe("!");
    expect(sigil("https://gitlab.com/g/s/app/-/merge_requests/12?tab=changes")).toBe("!");
  });

  test("writes everything else with #", () => {
    expect(sigil("https://github.com/acme/app/pull/12")).toBe("#");
    expect(sigil("https://gitlab.com/acme/app/-/issues/12")).toBe("#");
    expect(sigil(null)).toBe("#");
  });
});
