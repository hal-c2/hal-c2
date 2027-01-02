import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";
import {
  composerControls,
  effortName,
  getReasoningEffort,
  interactionModeLabel,
  runtimeModeLabel,
  speedMarker,
} from "./controls.ts";

describe("friendly labels", () => {
  it("maps runtime modes to the web's labels", () => {
    expect(runtimeModeLabel("approval-required")).toBe("Supervised");
    expect(runtimeModeLabel("auto-accept-edits")).toBe("Auto-accept edits");
    expect(runtimeModeLabel("auto")).toBe("Auto");
    expect(runtimeModeLabel("full-access")).toBe("Full access");
  });

  it("maps interaction modes to Plan / Build", () => {
    expect(interactionModeLabel("plan")).toBe("Plan");
    expect(interactionModeLabel("default")).toBe("Build");
  });
});

describe("getReasoningEffort", () => {
  it("reads the reasoning option by any of its known ids", () => {
    expect(
      getReasoningEffort({ options: [{ id: "reasoningEffort", value: "high" }] } as never),
    ).toBe("high");
    expect(getReasoningEffort({ options: [{ id: "effort", value: "max" }] } as never)).toBe("max");
  });

  it("returns null when there is no reasoning option", () => {
    expect(getReasoningEffort({ options: [{ id: "fastMode", value: true }] } as never)).toBeNull();
    expect(getReasoningEffort(null)).toBeNull();
  });
});

describe("composerControls", () => {
  it("Given a thread, then it derives the current control state", () => {
    const detail = {
      interactionMode: "plan",
      runtimeMode: "approval-required",
      modelSelection: {
        instanceId: "codex",
        model: "gpt-5",
        options: [{ id: "effort", value: "high" }],
      },
    } as unknown as OrchestrationThread;
    expect(composerControls(detail)).toEqual({
      interactionMode: "plan",
      runtimeMode: "approval-required",
      model: "gpt-5",
      reasoning: "high",
    });
  });

  it("Given no thread, then it falls back to Build / full-access", () => {
    expect(composerControls(null)).toEqual({
      interactionMode: "default",
      runtimeMode: "full-access",
      model: null,
      reasoning: null,
    });
  });
});

describe("effortName", () => {
  const named = (id: string, value: unknown) => effortName({ options: [{ id, value }] } as never);

  it("words the effort under any of the ids the MC sends it by", () => {
    expect(named("reasoningEffort", "high")).toBe("High");
    expect(named("effort", "xhigh")).toBe("Extra High");
    expect(named("reasoning_effort", "low")).toBe("Low");
    expect(named("thinking", "max")).toBe("Max");
  });

  it("names none for a model without one, and draws no control characters", () => {
    expect(effortName(null)).toBeNull();
    expect(named("fastMode", true)).toBeNull();
    // Claude's switch, not one of Pi's levels.
    expect(named("thinking", true)).toBeNull();
    expect(named("effort", "")).toBeNull();
    expect(named("effort", "max\u001b[2J")).not.toContain("\u001b");
  });
});

describe("speedMarker", () => {
  const speed = (id: string, value: string | boolean) =>
    speedMarker({ instanceId: "codex", model: "gpt-5.5", options: [{ id, value }] } as never);

  it("marks Fast once and Ultrafast twice, and the standard speed not at all", () => {
    expect(speed("serviceTier", "priority")).toBe("↯");
    expect(speed("serviceTier", "fast")).toBe("↯");
    expect(speed("fastMode", true)).toBe("↯");
    expect(speed("serviceTier", "ultrafast")).toBe("↯↯");
    expect(speed("serviceTier", "default")).toBe("");
    expect(speed("serviceTier", "flex")).toBe("");
    expect(speed("fastMode", false)).toBe("");
    expect(speedMarker(null)).toBe("");
  });
});
