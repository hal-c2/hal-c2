import { describe, expect, it } from "bun:test";
import type { ModelSelection } from "@hal-c2/contracts";

import {
  createFallbackDismissals,
  spentDefaultKey,
  type SpentDefault,
} from "./fallbackDismissals.ts";
import { memoryMutedThreads } from "./mutedThreads.ts";

const NOW = Date.parse("2026-12-27T12:00:00.000Z");
const spent = (over: Partial<SpentDefault> = {}): SpentDefault => ({
  machineId: "home",
  model: { instanceId: "codex", model: "gpt-6.1-sol" } as ModelSelection,
  resetsAt: "2026-12-27T15:00:00.000Z",
  ...over,
});

describe("dismissed fallback notices", () => {
  it("hold for the window they were dismissed in, over a restart, whatever its readings' drift", () => {
    const store = memoryMutedThreads();
    createFallbackDismissals(store).dismiss(spent());
    const restarted = createFallbackDismissals(store);
    expect(restarted.dismissed(spent(), NOW)).toBe(true);
    expect(restarted.dismissed(spent({ resetsAt: "2026-12-27T15:00:01.250Z" }), NOW)).toBe(true);
    expect(restarted.dismissed(spent({ resetsAt: "2026-12-27T20:00:00.000Z" }), NOW)).toBe(false);
  });

  it("are for one default on one machine", () => {
    const dismissals = createFallbackDismissals(memoryMutedThreads());
    dismissals.dismiss(spent());
    expect(dismissals.dismissed(spent({ machineId: "laptop" }), NOW)).toBe(false);
    const other = { instanceId: "codex", model: "gpt-5.5" } as ModelSelection;
    expect(dismissals.dismissed(spent({ model: other }), NOW)).toBe(false);
  });

  it("keep one entry per default", () => {
    const store = memoryMutedThreads();
    const dismissals = createFallbackDismissals(store);
    dismissals.dismiss(spent());
    dismissals.dismiss(spent({ resetsAt: "2026-12-27T20:00:00.000Z" }));
    expect(store.load()).toEqual(["home/codex/gpt-6.1-sol@2026-12-27T20:00:00.000Z"]);
  });

  it("last until the reset known when a later reading names none", () => {
    const dismissals = createFallbackDismissals(memoryMutedThreads());
    dismissals.dismiss(spent());
    expect(dismissals.dismissed(spent({ resetsAt: null }), NOW)).toBe(true);
    const later = Date.parse("2026-12-27T15:00:00.000Z");
    expect(dismissals.dismissed(spent({ resetsAt: null }), later)).toBe(false);
  });

  it("with no reset time end once the default is in use again", () => {
    const store = memoryMutedThreads();
    const dismissals = createFallbackDismissals(store);
    const untimed = spent({ resetsAt: null });
    dismissals.dismiss(untimed);
    dismissals.settle(() => false);
    expect(dismissals.dismissed(untimed, NOW)).toBe(true);
    dismissals.settle((key) => key === spentDefaultKey(untimed));
    expect(dismissals.dismissed(untimed, NOW)).toBe(false);
    expect(store.load()).toEqual([]);
  });

  it("with a reset time do not end early", () => {
    const dismissals = createFallbackDismissals(memoryMutedThreads());
    dismissals.dismiss(spent());
    dismissals.settle(() => true);
    expect(dismissals.dismissed(spent(), NOW)).toBe(true);
  });

  it("hold for the run when nothing can be saved, and keep another terminal's", () => {
    const broken = createFallbackDismissals({ load: () => [], save: () => {} });
    broken.dismiss(spent());
    expect(broken.dismissed(spent(), NOW)).toBe(true);
    const store = memoryMutedThreads();
    const one = createFallbackDismissals(store);
    createFallbackDismissals(store).dismiss(spent({ machineId: "laptop" }));
    one.dismiss(spent());
    expect(store.load()).toHaveLength(2);
  });
});
