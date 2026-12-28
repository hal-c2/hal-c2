import { describe, expect, it } from "bun:test";

import { DEFAULT_KEY_NAMES } from "../keymap.ts";
import { type TuiStatusRowInput, buildStatusRow } from "./statusState.ts";

const row = (overrides: Partial<TuiStatusRowInput>) =>
  buildStatusRow({
    mainWidth: 160,
    status: { kind: "info", text: "Ready." },
    imagePreview: false,
    addingProject: false,
    questionBanner: null,
    terminalOpen: false,
    threadHints: [],
    sourceControlOpen: false,
    working: false,
    draft: false,
    reconnecting: false,
    pinnedError: null,
    ...overrides,
  });

describe("status row beside a pinned error", () => {
  it("takes only the room the two messages need, leaving the rest to the key hints", () => {
    const state = row({
      mainWidth: 100,
      status: { kind: "success", text: "Pulled." },
      pinnedError: "Offline",
    });
    expect(state.pinned).toBe("✗ Offline · ");
    expect(state.hint).toContain("click error or ^K to dismiss");
    expect(state.label).toBe("✓ Pulled.");
    // Half of 100 columns would leave the hints 48 cells; two short messages need less.
    expect(state.hint.length).toBeGreaterThan(60);
  });

  it("shares half the row at most, cutting the error before the newer message", () => {
    const state = row({
      status: { kind: "success", text: "Setting saved" },
      pinnedError: "x".repeat(300),
    });
    expect(state.label).toBe("✓ Setting saved");
    expect(state.pinned.length + state.label.length).toBeLessThanOrEqual(80);
    expect(state.pinned.length).toBeGreaterThan(" · ".length);
  });

  it("shows an error that is the status itself once, as the label", () => {
    const state = row({ status: { kind: "error", text: "Offline" }, pinnedError: "Offline" });
    expect(state.pinned).toBe("");
    expect(state.label).toBe("✗ Offline");
    expect(state.hint).toContain("click error or ^K to dismiss");
    expect(state.errorPinned).toBe(true);
  });

  it("promises only the click where ^K does not open the palette", () => {
    for (const overrides of [{ terminalOpen: true }, { imagePreview: true }]) {
      const state = row({
        status: { kind: "error", text: "Offline" },
        pinnedError: "Offline",
        ...overrides,
      });
      expect(state.hint).toContain("click error to dismiss");
      expect(state.hint).not.toContain("^K to dismiss");
    }
  });

  it("promises only the click where the active layer binds no ^K palette", () => {
    const state = row({
      status: { kind: "error", text: "Offline" },
      pinnedError: "Offline",
      paletteAvailable: false,
    });
    expect(state.hint).toContain("click error to dismiss");
    expect(state.hint).not.toContain("^K to dismiss");
  });

  it("promises no key when the palette has none", () => {
    const state = row({
      status: { kind: "error", text: "Offline" },
      pinnedError: "Offline",
      keyName: () => null,
    });
    expect(state.hint).toContain("click error to dismiss");
    expect(state.hint).not.toContain("^K");
    expect(state.hint).not.toContain("commands");
  });

  it("names the key the palette is bound to", () => {
    const state = row({
      status: { kind: "error", text: "Offline" },
      pinnedError: "Offline",
      keyName: (action, mode) =>
        action === "palette.open" ? "^T" : DEFAULT_KEY_NAMES(action, mode),
    });
    expect(state.hint).toContain("click error or ^T to dismiss");
    expect(state.hint).toContain("^T commands");
    expect(state.hint).not.toContain("^K");
  });

  it("keeps the dismiss hint visible beside a long pinned error", () => {
    const state = row({
      mainWidth: 100,
      status: { kind: "error", text: "x".repeat(300) },
      pinnedError: "x".repeat(300),
    });
    expect(state.hint).toContain("click error or ^K to dismiss");
  });

  it("does not add the dismiss hint when no error is pinned", () => {
    const state = row({ status: { kind: "error", text: "Offline" } });
    expect(state.label).toBe("✗ Offline");
    expect(state.errorPinned).toBe(false);
    expect(state.hint).not.toContain("click error or ^K to dismiss");
  });

  it("shares at most half of a narrow row", () => {
    const state = row({
      mainWidth: 50,
      status: { kind: "success", text: "Setting saved" },
      pinnedError: "x".repeat(300),
    });
    // 50 columns: the status takes 25 cells, the key hints keep the rest of the 48.
    expect(Bun.stringWidth(state.pinned) + Bun.stringWidth(state.label)).toBeLessThanOrEqual(25);
    expect(Bun.stringWidth(state.hint)).toBeGreaterThanOrEqual(23);
    expect(state.pinned.length).toBeGreaterThan(" · ".length);
  });

  it("counts a wide-character error in terminal cells, not UTF-16 units", () => {
    const wide = "接続できません".repeat(10);
    const state = row({
      mainWidth: 100,
      status: { kind: "success", text: "Pulled." },
      pinnedError: wide,
    });
    // Half of 100 columns is 50 cells; the error is cut to what is left of that.
    expect(Bun.stringWidth(state.pinned) + Bun.stringWidth(state.label)).toBeLessThanOrEqual(50);
    expect(Bun.stringWidth(state.pinned)).toBeGreaterThan(30);
  });
});
