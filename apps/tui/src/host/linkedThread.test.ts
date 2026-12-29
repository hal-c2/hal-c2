import { describe, expect, it } from "bun:test";

import type { TuiShellSnapshot } from "../orchestrationV2Adapter.ts";
import { GONE_LINK, HIDDEN_LINK, threadLinkLabels, UNREACHABLE_LINK } from "./linkedThread.ts";

const shell = (title: string): TuiShellSnapshot =>
  ({
    projects: [],
    threads: [{ id: "t2", title }],
    machines: [
      { id: "env-local", label: "laptop", online: true },
      { id: "server", label: "server", online: false },
    ],
    movedAway: [{ id: "t3", movedTo: { label: "server", environmentId: "server" } }],
  }) as never;

describe("threadLinkLabels", () => {
  it("draws a title as text: no escape sequences, one line, cut to fit", () => {
    const hostile = `\u001b[2J**Fix**\n\u001b]8;;https://x.test\u0007checkout ${"x".repeat(100)}`;
    const label = threadLinkLabels(shell(hostile), "env-local")("hal-c2://thread/t2")!;
    // oxlint-disable-next-line no-control-regex
    expect(label).not.toMatch(/[\u0000-\u001f\u007f-\u009f]/);
    // Markdown is left as it was written, never read.
    expect(label.startsWith("**Fix** checkout x")).toBe(true);
    expect(Bun.stringWidth(label)).toBeLessThanOrEqual(60);
  });

  it("puts the icon its project was given before the title, when a terminal can write it", () => {
    const titled = (projectIcon: unknown) => {
      const list = {
        ...shell("Fix checkout"),
        projects: [{ id: "shop", projectIcon }],
        threads: [{ id: "t2", title: "Fix checkout", projectId: "shop" }],
      } as unknown as TuiShellSnapshot;
      return threadLinkLabels(list, "env-local")("hal-c2://thread/t2");
    };
    expect(titled({ kind: "emoji", emoji: "🛒" })).toBe("🛒 Fix checkout");
    expect(titled({ kind: "emoji", emoji: "\u001b[2J🛒" })).toBe("🛒 Fix checkout");
    expect(titled({ kind: "monogram", text: "SH", color: "blue" })).toBe("[SH] Fix checkout");
    expect(titled({ kind: "lucide", name: "folder", color: "blue" })).toBe("Fix checkout");
    expect(titled(null)).toBe("Fix checkout");
  });

  it("says which threads cannot be opened, and keeps the label when it cannot tell", () => {
    const label = threadLinkLabels(shell("Fix checkout"), "env-local");
    expect(label("hal-c2://thread/env-local/gone")).toBe(GONE_LINK);
    expect(label("hal-c2://thread/server/gone")).toBe(UNREACHABLE_LINK);
    expect(label("hal-c2://thread/t3")).toBe(UNREACHABLE_LINK);
    expect(label("hal-c2://thread/gone")).toBeNull();
    expect(label("https://x.test/t2")).toBeNull();
    // The list left settled threads of that environment out: it may be one of those.
    const some = {
      ...shell("Fix checkout"),
      projects: [
        { id: "shop", machineId: "env-local" },
        { id: "server:site", machineId: "server" },
      ],
    };
    const labelled = (projectId: string) => {
      const settledLeftOut = [{ projectId, plugin: false, count: 3 }];
      const list = { ...some, settledLeftOut } as unknown as TuiShellSnapshot;
      return threadLinkLabels(list, "env-local")("hal-c2://thread/env-local/gone");
    };
    expect(labelled("shop")).toBeNull();
    expect(labelled("server:site")).toBe(GONE_LINK);
    // Before the MC has said which environment it is.
    expect(threadLinkLabels(shell("Fix checkout"), null)("hal-c2://thread/server/gone")).toBeNull();
  });

  it("names no thread that is hidden, or that may be, while tagged threads are hidden", () => {
    const whole = shell("Fix checkout");
    const hiding = { ...whole, threads: [], whole } as unknown as TuiShellSnapshot;
    const label = threadLinkLabels(hiding, "env-local");
    expect(label("hal-c2://thread/t2")).toBe(HIDDEN_LINK);
    expect(label("hal-c2://thread/unseen")).toBe(HIDDEN_LINK);
    expect(label("hal-c2://thread/env-local/gone")).toBe(HIDDEN_LINK);
  });
});
