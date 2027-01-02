import { describe, expect, it } from "bun:test";

import { offeredCompaction, waitsForCompaction } from "./compactOffer.ts";

const from = "2026-12-29T10:00:00.000Z";
const at = Date.parse(from);
const offer = { tokens: 140_000, from, providerInstanceId: "claudeAgent" };
const claude = (idleCompaction?: "onReturn" | "beforeCacheExpires" | "off") =>
  ({ instanceId: "claudeAgent", ...(idleCompaction ? { idleCompaction } : {}) }) as never;

describe("offeredCompaction", () => {
  it("offers what the thread holds from the moment it has been idle long enough", () => {
    expect(offeredCompaction(offer, claude("onReturn"), at - 1)).toBeNull();
    expect(offeredCompaction(offer, claude("onReturn"), at)).toBe(140_000);
  });

  it("offers a thread that missed its compaction before the cache expired, and never one set to Never", () => {
    expect(offeredCompaction(offer, claude("beforeCacheExpires"), at)).toBe(140_000);
    expect(offeredCompaction(offer, claude("off"), at)).toBeNull();
  });

  it("offers nothing for another provider, one not known, or an MC that says nothing of it", () => {
    const codex = { instanceId: "codex" } as never;
    const work = { instanceId: "claude-work", idleCompaction: "onReturn" } as never;
    expect(offeredCompaction(offer, codex, at)).toBeNull();
    expect(offeredCompaction(offer, work, at)).toBeNull();
    expect(offeredCompaction(offer, undefined, at)).toBeNull();
    expect(offeredCompaction(offer, claude(), at)).toBeNull();
    expect(offeredCompaction(null, claude("onReturn"), at)).toBeNull();
  });
});

describe("waitsForCompaction", () => {
  it("is every message but the provider's own commands", () => {
    expect(waitsForCompaction("Carry on")).toBe(true);
    expect(waitsForCompaction("/compactor is slow")).toBe(true);
    expect(waitsForCompaction("/compact")).toBe(false);
    expect(waitsForCompaction(" /Compact keep the API notes")).toBe(false);
    expect(waitsForCompaction("/logout")).toBe(false);
  });

  it("is a new goal, but not a command that only looks at the goal or ends it", () => {
    expect(waitsForCompaction("/goal ship the fix")).toBe(true);
    expect(waitsForCompaction("/goal clear the backlog")).toBe(true);
    for (const text of ["/goal", " /goal Clear ", "/goal edit", "/goal pause", "/goal resume"]) {
      expect(waitsForCompaction(text)).toBe(false);
    }
    expect(waitsForCompaction("/Goal clear")).toBe(true);
  });
});
