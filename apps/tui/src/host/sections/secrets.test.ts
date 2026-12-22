import { describe, expect, test } from "bun:test";

import { secretProviderId, secretsWriteReason } from "./secrets.ts";

describe("secretsWriteReason", () => {
  test("leaves a session whose scopes are not known to the MC", () => {
    expect(secretsWriteReason(null)).toBeNull();
  });

  test("a legacy grant holds the scopes split from its parents", () => {
    expect(secretsWriteReason(["orchestration:operate", "terminal:operate"])).toBeNull();
  });

  test("a legacy grant without the terminal may only read", () => {
    expect(
      secretsWriteReason(["orchestration:read", "orchestration:operate", "review:write"]),
    ).toContain("(terminal:operate)");
  });

  test("an exact grant holds only what it names", () => {
    // Naming a split scope makes the grant exact: orchestration:operate no longer implies settings:write.
    expect(
      secretsWriteReason(["orchestration:operate", "terminal:operate", "filesystem:read"]),
    ).toContain("(settings:write)");
    expect(secretsWriteReason(["settings:write", "terminal:operate"])).toBeNull();
  });
});

test("a provider's id is its label in the characters an id may hold", () => {
  expect(secretProviderId("Work")).toBe("work");
  expect(secretProviderId(" My Team Vault ")).toBe("my-team-vault");
});
