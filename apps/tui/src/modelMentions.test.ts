import { describe, expect, it } from "bun:test";
import type { ServerProvider } from "@hal-c2/contracts";

import { matchModels, modelChip, modelMentions, modelsIn } from "./modelMentions.ts";
import { flattenModelOptions } from "./models.ts";

const model = (slug: string, name: string) => ({
  slug,
  name,
  isCustom: false,
  capabilities: null,
});
const provider = (change: object) =>
  ({ enabled: true, models: [], ...change }) as unknown as ServerProvider;

const PROVIDERS = [
  provider({
    instanceId: "claude",
    driver: "claudeAgent",
    displayName: "Claude",
    models: [model("claude-opus-5-5", "Opus 5.5"), model("claude-haiku-5-5", "Haiku 5.5")],
  }),
  provider({
    instanceId: "codex",
    driver: "codex",
    displayName: "Codex",
    status: "error",
    models: [model("gpt-5.5", "GPT-5.5")],
  }),
];
const MENTIONS = modelMentions(flattenModelOptions(PROVIDERS), PROVIDERS);
const names = (query: string) => matchModels(MENTIONS, query).map((mention) => mention.name);

describe("modelMentions", () => {
  it("names the models of the providers that can run one", () => {
    expect(MENTIONS.map((mention) => mention.token)).toEqual([
      "model:claude/claude-opus-5-5",
      "model:claude/claude-haiku-5-5",
    ]);
    expect(modelChip(MENTIONS[0]!)).toBe("✻ Opus 5.5");
  });
});

describe("matchModels", () => {
  it("matches the start of a word of the model's or provider's name", () => {
    expect(names("opus")).toEqual(["Opus 5.5"]);
    expect(names("OP")).toEqual(["Opus 5.5"]);
    expect(names("claude")).toEqual(["Opus 5.5", "Haiku 5.5"]);
    expect(names("claude hai")).toEqual(["Haiku 5.5"]);
    expect(names("pus")).toEqual([]);
    expect(names("claude gpt")).toEqual([]);
  });

  it("offers none for a word of one letter, or none at all", () => {
    for (const query of ["", "  ", "o", "claude o"]) expect(names(query)).toEqual([]);
  });
});

describe("modelsIn", () => {
  const known = new Map(MENTIONS.map((mention) => [mention.token, mention]));
  const found = (text: string) => modelsIn(text, known).map((mention) => mention.name);

  it("finds each model on offer once, at the end of a sentence too", () => {
    const opus = "model:claude/claude-opus-5-5";
    expect(found(`ask ${opus}. Then (${opus}) and "model:claude/claude-haiku-5-5"`)).toEqual([
      "Opus 5.5",
      "Haiku 5.5",
    ]);
  });

  it("finds none that is unknown or inside another word", () => {
    expect(found("model:codex/gpt-5.5 model:claude/other")).toEqual([]);
    expect(found("supermodel:claude/claude-opus-5-5")).toEqual([]);
  });
});
