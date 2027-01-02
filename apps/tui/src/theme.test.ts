import { describe, expect, it } from "bun:test";
import { getBaseAttributes, MarkdownRenderable, TextAttributes } from "@opentui/core";
import { createTestRenderer } from "@opentui/core/testing";

import type { TuiThreadShell as OrchestrationThreadShell } from "./orchestrationV2Adapter.ts";
import {
  ansi,
  createTuiSyntaxStyle,
  readableColour,
  relativeTime,
  resolveProjectStatus,
  resolveThreadStatus,
  setColourTheme,
  statusGlyphColor,
  threadStatusChangesAt,
  threadStatusText,
  THEME,
} from "./theme.ts";

describe("a colour that is not the theme's", () => {
  type Rgb = readonly number[];
  const luminance = (rgb: Rgb) => {
    const [r, g, b] = rgb
      .slice(0, 3)
      .map((v) => (v / 255 <= 0.04045 ? v / 255 / 12.92 : ((v / 255 + 0.055) / 1.055) ** 2.4));
    return 0.2126 * r! + 0.7152 * g! + 0.0722 * b!;
  };
  const contrast = (a: Rgb, b: Rgb) => {
    const [low, high] = [luminance(a), luminance(b)].toSorted((x, y) => x - y);
    return (high! + 0.05) / (low! + 0.05);
  };
  const ACCENTS = ["#000080", "#2563eb", "#d97757", "#ffff00", "#111111", "#fafafa"];

  it("reads on the theme's background, and on black and white where that is not known", () => {
    try {
      for (const accent of ACCENTS) {
        setColourTheme("terminal");
        const colour = readableColour(accent)!.toInts();
        expect(contrast(colour, [0, 0, 0])).toBeGreaterThan(4.2);
        expect(contrast(colour, [255, 255, 255])).toBeGreaterThan(4.2);
        for (const theme of ["solarized", "gruvbox"] as const) {
          setColourTheme(theme);
          expect(
            contrast(readableColour(accent)!.toInts(), THEME.bg.toInts()),
            `${accent} on ${theme}`,
          ).toBeGreaterThanOrEqual(4.4);
        }
      }
    } finally {
      setColourTheme("terminal");
    }
  });

  it("is none when it is no colour, or the terminal shows none", () => {
    expect(readableColour("teal-ish")).toBeNull();
    expect(readableColour(undefined)).toBeNull();
    try {
      setColourTheme("none");
      expect(readableColour("#2563eb")).toBeNull();
    } finally {
      setColourTheme("terminal");
    }
  });
});

/** Minimal thread-shell fixture — only the fields the status resolvers read. */
const tshell = (over: Partial<OrchestrationThreadShell>): OrchestrationThreadShell =>
  ({
    hasPendingApprovals: false,
    hasPendingUserInput: false,
    hasActionableProposedPlan: false,
    session: null,
    ...over,
  }) as unknown as OrchestrationThreadShell;

describe("how long a status has lasted", () => {
  const start = "2026-07-15T12:00:00.000Z";
  const working = resolveThreadStatus(
    tshell({ session: { status: "running" } as never, workingSince: start }),
  );
  const after = (seconds: number) => Date.parse(start) + seconds * 1000;

  it("counts seconds, then whole minutes, then hours, then days", () => {
    for (const [seconds, text] of [
      [-5, "Working 0s"],
      [26, "Working 26s"],
      [60, "Working 1m"],
      [119, "Working 1m"],
      [3600, "Working 1h"],
      [3900, "Working 1h 5m"],
      [86_399, "Working 23h 59m"],
      [86_400, "Working 1d"],
      [3 * 86_400 + 4 * 3600 + 300, "Working 3d 4h"],
    ] as const) {
      expect(threadStatusText(working, after(seconds))).toBe(text);
    }
  });

  it("is due when its words next change, and never for a status with no time", () => {
    expect(threadStatusChangesAt(working, after(26.4))).toBe(after(27));
    expect(threadStatusChangesAt(working, after(59.5))).toBe(after(60));
    expect(threadStatusChangesAt(working, after(90))).toBe(after(120));
    expect(threadStatusChangesAt(working, after(86_390))).toBe(after(86_400));
    expect(threadStatusChangesAt(working, after(86_500))).toBe(after(90_000));
    const idle = resolveThreadStatus(tshell({ workingSince: start }));
    expect(threadStatusText(idle, after(26))).toBe(idle.label);
    expect(threadStatusChangesAt(idle, after(26))).toBeNull();
  });
});

describe("resolveThreadStatus", () => {
  it("Given a pending approval, then it outranks a running session", () => {
    const status = resolveThreadStatus(
      tshell({
        hasPendingApprovals: true,
        session: { status: "running" } as never,
      }),
    );
    expect(status.key).toBe("pending-approval");
    expect(status.color).toBe("red");
  });

  it("Given its machine is offline, then that is all it says, whatever it did last", () => {
    const status = resolveThreadStatus(
      tshell({ offline: true, hasPendingApprovals: true, session: { status: "running" } as never }),
    );
    expect([status.key, status.label]).toEqual(["offline", "offline"]);
  });

  it("Given awaiting input (no approval), then it resolves to awaiting-input", () => {
    expect(resolveThreadStatus(tshell({ hasPendingUserInput: true })).key).toBe("awaiting-input");
  });

  it("Given only awaited background work, then it reads Waiting, not Working", () => {
    const status = resolveThreadStatus(
      tshell({
        waitingOnBackground: true,
        session: { status: "running" } as never,
      }),
    );
    expect(status.key).toBe("waiting");
    expect(status.label).toBe("Waiting");
  });

  it("Given a pending approval and awaited work, then the approval wins", () => {
    expect(
      resolveThreadStatus(tshell({ hasPendingApprovals: true, waitingOnBackground: true })).key,
    ).toBe("pending-approval");
  });

  it("Given a running session and no flags, then it resolves to working", () => {
    expect(resolveThreadStatus(tshell({ session: { status: "running" } as never })).key).toBe(
      "working",
    );
  });

  it.each([
    ["preparing", "Setting up"],
    ["queued", "Queued"],
    ["starting", "Starting"],
  ] as const)("Given a session still %s, then it reads %s", (startingAs, label) => {
    const status = resolveThreadStatus(
      tshell({ session: { status: "starting" } as never, startingAs }),
    );
    expect(status.label).toBe(label);
  });

  it("Given a run stopped by a usage limit, then it reads Limited and still ranks as failed", () => {
    const failed = { session: { status: "error" } as never };
    const limited = resolveThreadStatus(tshell({ ...failed, lastErrorClass: "usage_limit" }));
    expect([limited.label, limited.key]).toEqual(["Limited", "error"]);
    expect(resolveThreadStatus(tshell(failed)).label).toBe("Failed");
  });

  it("Given no session, then it falls back to idle", () => {
    expect(resolveThreadStatus(tshell({ session: null })).key).toBe("idle");
  });

  describe("Given a goal that stopped", () => {
    const now = "2026-12-28T12:00:00.000Z";
    const label = (over: Partial<OrchestrationThreadShell>) =>
      resolveThreadStatus(
        tshell({ session: { status: "ready" } as never, goalStatus: "paused", ...over }),
        now,
      ).label;
    const ended = (lastVisitedAt: string) => ({
      latestTurn: { completedAt: "2026-12-28T11:00:00.000Z" } as never,
      lastVisitedAt,
    });
    const seen = ended("2026-12-28T11:30:00.000Z");
    const unseen = ended("2026-12-28T10:30:00.000Z");
    const session = (status: string) => ({ session: { status } as never });

    it("then a thread at rest says why, however its last run ended", () => {
      expect(label({})).toBe("Paused");
      expect(label({ session: null })).toBe("Paused");
      expect(label(seen)).toBe("Paused");
      expect(label({ ...seen, ...session("interrupted") })).toBe("Paused");
      expect(label({ ...seen, ...session("error") })).toBe("Paused");
      expect(label({ goalStatus: "blocked" })).toBe("Blocked");
      expect(label({ goalStatus: "usage_limited" })).toBe("Limited");
      expect(label({ goalStatus: "budget_limited" })).toBe("Limited");
    });

    it("then work, a request, a failure and news still say theirs", () => {
      expect(label({ hasPendingApprovals: true })).toBe("Needs approval");
      expect(label({ hasPendingUserInput: true })).toBe("Needs answer");
      expect(label({ hasActionableProposedPlan: true })).toBe("Plan ready");
      expect(label({ waitingOnBackground: true })).toBe("Waiting");
      expect(label({ backgroundLiveness: "working" })).toBe("Working");
      expect(label(session("running"))).toBe("Working");
      expect(label(session("starting"))).toBe("Starting");
      expect(label(session("error"))).toBe("Failed");
      expect(label(unseen)).toBe("Done");
      expect(label({ ...unseen, ...session("interrupted") })).toBe("Stopped");
      expect(
        label({
          ...seen,
          lastVisitedAt: "2026-12-28T11:10:00.000Z",
          snoozedAt: "2026-12-28T11:15:00.000Z",
          snoozedUntil: "2026-12-28T11:45:00.000Z",
        }),
      ).toBe("Woke");
    });

    it("then its project says so only when no thread has more to say", () => {
      const paused = tshell({ ...session("ready"), goalStatus: "paused" });
      const at = (over: Partial<OrchestrationThreadShell>) =>
        resolveProjectStatus([tshell(over), paused], now)?.label;
      expect(at(session("ready"))).toBe("Paused");
      expect(at({ ...unseen, ...session("ready") })).toBe("Done");
    });
  });
});

describe("resolveProjectStatus", () => {
  it("Given all-idle threads, then it returns null", () => {
    expect(resolveProjectStatus([tshell({}), tshell({})])).toBeNull();
  });

  it("Given a mix, then it returns the highest-priority (lowest rank) non-idle status", () => {
    const status = resolveProjectStatus([
      tshell({ session: { status: "running" } as never }), // working, rank 3
      tshell({ hasPendingApprovals: true }), // pending-approval, rank 0
    ]);
    expect(status?.key).toBe("pending-approval");
  });

  it("Given a waiting thread before a working one, then the project reads Working", () => {
    const status = resolveProjectStatus([
      tshell({ waitingOnBackground: true }),
      tshell({ session: { status: "running" } as never }),
    ]);
    expect(status?.key).toBe("working");
  });
});

describe("relativeTime", () => {
  const ago = (ms: number) => new Date(Date.now() - ms).toISOString();

  it("Given < 60s, then 'now'", () => expect(relativeTime(ago(5_000))).toBe("now"));
  it("Given 90s, then '1m'", () => expect(relativeTime(ago(90_000))).toBe("1m"));
  it("Given ~3h, then '3h'", () => expect(relativeTime(ago(3 * 3_600_000))).toBe("3h"));
  it("Given ~2d, then '2d'", () => expect(relativeTime(ago(2 * 86_400_000))).toBe("2d"));
  it("Given a future timestamp, then 'now'", () =>
    expect(relativeTime(new Date(Date.now() + 60_000).toISOString())).toBe("now"));
});

describe("ansi", () => {
  it("Given a known colour name, then it returns an indexed-intent RGBA at that ANSI slot", () => {
    const red = ansi("red");
    expect(red.intent).toBe("indexed");
    expect(red.slot).toBe(1);
  });

  it("Given an unknown name, then it falls back to the terminal default foreground", () => {
    expect(ansi("chartreuse").intent).toBe("default");
  });
});

describe("createTuiSyntaxStyle", () => {
  it("styles Markdown hierarchy instead of flattening it to plain text", () => {
    const style = createTuiSyntaxStyle();
    try {
      expect(style.getStyle("markup.heading")).toMatchObject({
        bold: true,
      });
      expect(style.getStyle("markup.heading")?.fg?.intent).toBe("indexed");
      expect(style.getStyle("markup.heading")?.fg?.slot).toBe(6);
      expect(style.getStyle("markup.strong")?.bold).toBe(true);
      expect(style.getStyle("markup.italic")?.italic).toBe(true);
      expect(style.getStyle("markup.raw")?.fg?.slot).toBe(3);
      expect(style.getStyle("markup.raw")?.bg).toBeUndefined();
      expect(style.getStyle("markup.link.label")?.underline).toBe(true);
    } finally {
      style.destroy();
    }
  });

  it("applies the bold terminal attribute to rendered Markdown emphasis", async () => {
    const style = createTuiSyntaxStyle();
    const renderer = await createTestRenderer({ width: 24, height: 4 });
    try {
      renderer.renderer.root.add(
        new MarkdownRenderable(renderer.renderer, {
          id: "styled-markdown",
          content: "**Important**",
          syntaxStyle: style,
          streaming: true,
          width: 24,
        }),
      );
      await renderer.renderOnce();

      const lines = renderer.captureCharFrame().split("\n");
      const row = lines.findIndex((line) => line.includes("Important"));
      const column = row >= 0 ? (lines[row]?.indexOf("Important") ?? -1) : -1;
      expect(row).toBeGreaterThanOrEqual(0);
      expect(column).toBeGreaterThanOrEqual(0);

      const buffer = renderer.renderer.currentRenderBuffer;
      const attributes = buffer.buffers.attributes.slice(
        row * buffer.width + column,
        row * buffer.width + column + "Important".length,
      );
      expect(
        Array.from(attributes).every(
          (attribute) =>
            (getBaseAttributes(attribute) & TextAttributes.BOLD) === TextAttributes.BOLD,
        ),
      ).toBe(true);
    } finally {
      renderer.renderer.destroy();
      style.destroy();
    }
  });
});

describe("statusGlyphColor", () => {
  it("Given each tone, then it returns the matching glyph", () => {
    expect(statusGlyphColor("success").glyph).toBe("✓");
    expect(statusGlyphColor("error").glyph).toBe("✗");
    expect(statusGlyphColor("warning").glyph).toBe("!");
    expect(statusGlyphColor("busy").glyph).toBe("⟳");
    expect(statusGlyphColor("info").glyph).toBe("·");
  });

  it("Given a success tone, then the colour is the indexed green slot", () => {
    const { color } = statusGlyphColor("success");
    expect(color.intent).toBe("indexed");
    expect(color.slot).toBe(2);
  });
});
