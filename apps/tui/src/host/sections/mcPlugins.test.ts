import { describe, expect, test } from "bun:test";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { type CodeReviewFacts, NO_FACTS, sandboxWarnings } from "./codeReviewSettings.ts";
import { mcPlugins } from "./mcPlugins.ts";
import type { Machine } from "./shared.ts";

const MACHINE: Machine = {
  id: "here",
  label: "here",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

const SCHEMA = [
  { key: "readReviewMd", label: "Follow REVIEW.md", type: "boolean" },
  { key: "prompt", label: "Review prompt", type: "longText" },
];

// One machine's plugins, whose calls the test answers in any order and whose
// `reviews` topic it speaks on.
function harness(status = "running") {
  const plugins = [
    {
      id: "code-review",
      status,
      settingsSchema: SCHEMA,
      settings: { readReviewMd: true, prompt: "Be thorough." },
    },
    { id: "other", status: "running", settingsSchema: SCHEMA, settings: { prompt: "Mine." } },
  ];
  let topic: ((value: unknown) => void) | null = null;
  const calls: Array<{ method: string; payload: any; answer: (value: unknown) => void }> = [];
  let asked: ((text: string) => void) | null = null;
  const host = {
    client: {
      subscribePluginTopic: (_id: string, _name: string, on: (value: unknown) => void) => {
        topic = on;
        return () => (topic = null);
      },
      mcCall: (method: string, payload: unknown) =>
        method === "plugins.list"
          ? Promise.resolve({ plugins: structuredClone(plugins) })
          : new Promise((resolve) => calls.push({ method, payload, answer: resolve })),
    },
    machines: async () => [MACHINE],
    refresh: () => {},
    status: () => {},
    ask: (_field: unknown, submit: (text: string) => void) => (asked = submit),
    track: <T>(promise: T) => promise,
  } as unknown as SectionHost;
  const section = mcPlugins(host);
  const flush = async () => {
    for (let i = 0; i < 8; i += 1) await Promise.resolve();
  };
  const choose = (items: SectionItem[], prefix: string) => {
    const row = items.find(
      (item): item is Extract<SectionItem, { kind: "row" }> =>
        item.kind === "row" && item.label.startsWith(prefix),
    );
    if (!row) throw new Error(`no row ${prefix}`);
    row.run?.();
  };
  const texts = () =>
    (section.detail()?.items ?? []).map((item) =>
      item.kind === "row" ? `${item.label} ${item.value ?? ""}` : "text" in item ? item.text : "",
    );
  return {
    plugins,
    section,
    flush,
    texts,
    calls,
    topic: (value: unknown) => topic?.(value),
    following: () => topic !== null,
    open: async (id: string) => {
      choose(section.items(), id);
      await flush();
    },
    choose: (prefix: string) => choose(section.detail()!.items, prefix),
    fill: (text: string) => asked?.(text),
    answer: async (method: string, value: unknown = {}) => {
      calls
        .filter((call) => call.method === method)
        .at(-1)!
        .answer(value);
      await flush();
    },
    pending: (method: string, inner?: string) =>
      calls.filter((call) => call.method === method && (!inner || call.payload.method === inner)),
  };
}

const opened = async (status?: string) => {
  const h = harness(status);
  h.section.open();
  await h.flush();
  await h.open("code-review");
  return h;
};

describe("resetting the review prompt", () => {
  test("only the prompt goes back to its default", async () => {
    const h = await opened();
    h.choose("Follow REVIEW.md");
    h.choose("Reset the review prompt");
    expect(h.pending("plugins.saveSettings").map((call) => call.payload)).toEqual([
      { id: "code-review", settings: { prompt: null } },
    ]);
  });

  test("a prompt typed while the reset is saved stays", async () => {
    const h = await opened();
    h.choose("Reset the review prompt");
    h.choose("Review prompt");
    h.fill("Be strict.");
    await h.answer("plugins.saveSettings");
    expect(h.texts()).toContain("Review prompt Be strict.");
  });

  test("a reset that lands on another plugin's page leaves its prompt alone", async () => {
    const h = await opened();
    h.choose("Reset the review prompt");
    h.section.back();
    await h.open("other");
    h.choose("Review prompt");
    h.fill("Mine, changed.");
    await h.answer("plugins.saveSettings");
    expect(h.texts()).toContain("Review prompt Mine, changed.");
  });
});

describe("what the code-review settings say beyond the schema", () => {
  test("a warning the topic brings during the settings call is kept", async () => {
    const h = await opened();
    h.topic({ trustedWarnings: [{ message: "Newer warning." }] });
    await h.answer("plugins.call", { providers: [], sandboxMachines: {}, trustedWarnings: [] });
    expect(h.texts()).toContain("Newer warning.");
  });

  test("an agent only a sandbox runs is asked for its model by name", () => {
    const facts: CodeReviewFacts = {
      ...NO_FACTS,
      providers: [
        { instanceId: "codex", name: "Codex", models: [{}] },
        { instanceId: "claudeAgent", name: "Claude", models: [] },
        { instanceId: "grok", name: "Grok", models: [], sandboxable: false },
        { instanceId: "older", name: "Older" },
      ],
    };
    const said = (values: Record<string, unknown>, known = facts) =>
      sandboxWarnings({ sandbox: "openshell", ...values }, known).map((note) =>
        note.kind === "note" ? note.text : "",
      );
    expect(said({ provider: "claudeAgent" })).toEqual([
      "Claude is not installed on this machine, so its reviews fail until you type the model to review with in Model.",
    ]);
    expect(said({ provider: "claudeAgent", reviewTrustedOnThisMachine: true })).toEqual([
      "Claude is not installed on this machine, so reviews that need a sandbox fail until you type the model to review with in Model.",
    ]);
    // Not listed at all: called what the user typed.
    expect(said({ provider: "gone", model: " " })[0]).toStartWith("gone is not installed");
    expect(said({ provider: "claudeAgent", model: "claude-haiku-4-5" })).toEqual([]);
    expect(said({ provider: "codex" })).toEqual([]);
    // One that no sandbox runs is said to be that, and nothing is claimed without the facts.
    expect(said({ provider: "grok" })).toHaveLength(1);
    expect(said({ provider: "grok" })[0]).toContain("cannot run in yet");
    expect(said({ provider: "older" })).toEqual([]);
    expect(said({ provider: "claudeAgent" }, NO_FACTS)).toEqual([]);
  });

  test("an unset review sandbox is OpenShell, and says when the machine has none", () => {
    const facts: CodeReviewFacts = {
      ...NO_FACTS,
      providers: [
        { instanceId: "codex", name: "Codex", models: [{}] },
        { instanceId: "grok", name: "Grok", models: [{}], sandboxable: false },
      ],
      sandboxMachines: {
        os: { ready: true },
        openshell: { ready: false, reason: "Install it from Settings › Review sandboxes." },
      },
    };
    const said = (values: Record<string, unknown>) =>
      sandboxWarnings(values, facts).map((note) => (note.kind === "note" ? note.text : ""));
    expect(said({ provider: "codex" })).toEqual(["Install it from Settings › Review sandboxes."]);
    expect(said({ provider: "grok" })[0]).toContain("Pick Claude or Codex");
    expect(said({ provider: "grok", sandbox: "os" })).toEqual([]);
  });

  test("they are read once the plugin is turned on", async () => {
    const h = await opened("disabled");
    expect(h.pending("plugins.call", "settings")).toHaveLength(0);
    h.choose("Turn on");
    h.plugins[0]!.status = "running";
    await h.answer("plugins.enable");
    expect(h.pending("plugins.call", "settings")).toHaveLength(1);
    expect(h.following()).toBe(true);
  });
});
