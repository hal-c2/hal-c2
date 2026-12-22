import { describe, expect, it } from "bun:test";

import { modelButtonName, modelFullName, modelShortName, servedModelName } from "./modelNames.ts";

describe("modelShortName", () => {
  it("drops the family prefix its own provider already says", () => {
    expect(modelShortName("Claude Opus 5.5", "claudeAgent")).toBe("Opus 5.5");
    expect(modelShortName("GPT-5.5-Codex", "codex")).toBe("5.5 Codex");
  });

  it("keeps the family when the rest is only a version", () => {
    expect(modelShortName("GPT-5.5", "codex")).toBeNull();
  });

  it("elsewhere keeps the family unless the rest still names a model", () => {
    expect(modelShortName("Claude Sonnet 5", "opencode")).toBe("Sonnet 5");
    expect(modelShortName("GPT-5 Mini", "opencode")).toBeNull();
  });

  it("drops an aggregator's vendor prefix", () => {
    expect(modelShortName("NVIDIA: Nemotron 3 Super", "opencode")).toBe("Nemotron 3 Super");
  });
});

describe("modelButtonName", () => {
  it("prefers the manifest's short name, without the sub-provider", () => {
    expect(modelButtonName({ name: "Claude Opus 5.5", shortName: "Opus" }, "claudeAgent")).toBe(
      "Opus",
    );
    expect(
      modelButtonName({ name: "Moonshot / Kimi K3", subProvider: "Moonshot" }, "opencode"),
    ).toBe("Kimi K3");
    expect(modelFullName({ name: "Moonshot / Kimi K3", subProvider: "Moonshot" })).toBe("Kimi K3");
  });
});

describe("servedModelName", () => {
  it("names the model that answered when it says more than the pick", () => {
    expect(servedModelName("opus", "claude-opus-5-5[1m]")).toBe("claude-opus-5-5");
    expect(servedModelName("auto", "gpt-5.5")).toBe("gpt-5.5");
    expect(servedModelName("gpt-5.5", "gpt-5.4-mini")).toBe("gpt-5.4-mini");
  });

  it("says nothing for no report or the model picked, dated or suffixed", () => {
    expect(servedModelName("opus", undefined)).toBeNull();
    expect(servedModelName("gpt-5.5", "gpt-5.5")).toBeNull();
    expect(servedModelName("claude-opus-5-5[1m]", "claude-opus-5-5")).toBeNull();
    expect(servedModelName("claude-haiku-4-5", "claude-haiku-4-5-20251001")).toBeNull();
    expect(servedModelName("Claude-Opus-5-5", "claude-opus-5-5")).toBeNull();
  });
});
