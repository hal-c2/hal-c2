import { describe, expect, test } from "bun:test";

import { FALLBACK_PROVIDERS, HAIKU } from "../../../features/support/fallbackWorld.ts";
import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { fallbackModelSection } from "./modelSetting.ts";
import type { Machine } from "./shared.ts";

const machine = (id: string, local: boolean): Machine => ({
  id,
  label: id,
  local,
  online: true,
  version: null,
  capabilities: null,
  host: null,
});

type Row = Extract<SectionItem, { kind: "row" }>;

/** This machine falls back to Haiku; the laptop, when there is one, to nothing. */
function harness({ peer = false, listing = async () => FALLBACK_PROVIDERS as unknown } = {}) {
  const stored: Record<string, Record<string, unknown>> = {
    here: { fallbackModelSelection: HAIKU, theme: "dark" },
    laptop: { fallbackModelSelection: null },
  };
  const statuses: string[] = [];
  const asked: string[] = [];
  let refuse: string | null = null;
  let gate: Promise<void> | null = null;
  const machines = [machine("here", true), ...(peer ? [machine("laptop", false)] : [])];
  const host = {
    client: {
      getServerConfig: async () => ({ providers: await listing() }),
      mcCall: async (method: string, payload: any, machineId?: string) => {
        const id = machineId ?? "here";
        asked.push(`${method} ${id}`);
        if (method === "hal-c2.readSettings") {
          const read = { settings: structuredClone(stored[id]), version: 1 };
          const waits = gate;
          gate = null;
          await waits;
          return read;
        }
        if (method === "server.refreshProviders") return { providers: [FALLBACK_PROVIDERS[1]] };
        if (refuse) throw new Error(refuse);
        stored[id] = payload.settings;
        return { version: 2 };
      },
    },
    store: { getState: () => ({ shell: { machines, projects: [] } }) },
    machines: async () => machines,
    refresh: () => {},
    select: () => {},
    status: (text: string) => statuses.push(text),
    track: <T>(promise: T) => promise,
  } as unknown as SectionHost;
  const section = fallbackModelSection(host);
  const flush = async () => {
    for (let i = 0; i < 40; i += 1) await Promise.resolve();
  };
  const rows = () => section.page().items.filter((item): item is Row => item.kind === "row");
  const choose = async (id: string) => {
    rows().find((row) => row.id === id)!.run!();
    await flush();
  };
  const open = async () => {
    section.open(undefined);
    await flush();
  };
  return {
    section,
    stored,
    statuses,
    asked,
    open,
    choose,
    flush,
    values: () => rows().map((row) => [row.label, row.value]),
    labels: () => rows().map((row) => row.label),
    notes: () => section.page().items.flatMap((item) => (item.kind === "note" ? [item.text] : [])),
    refuse: (reason: string) => (refuse = reason),
    /** Holds the next read's answer, taken as it is asked, until the returned call. */
    holdRead: () => {
      let release = () => {};
      gate = new Promise((done) => (release = done));
      return release;
    },
  };
}

describe("the fallback model's settings", () => {
  test("show the model with its effort, and save an effort beside it", async () => {
    const h = harness();
    await h.open();
    expect(h.values()).toEqual([
      ["Fallback model", "Claude · Haiku"],
      ["Effort", "Medium"],
    ]);
    await h.choose("effort");
    expect(h.labels()).toEqual(["Low", "Medium", "High"]);
    await h.choose("effort-high");
    expect(h.values()[1]).toEqual(["Effort", "High"]);
    expect(h.stored.here).toEqual({
      theme: "dark",
      fallbackModelSelection: { ...HAIKU, options: [{ id: "effort", value: "high" }] },
    });
  });

  test("none clears it and offers no effort", async () => {
    const h = harness();
    await h.open();
    await h.choose("model");
    await h.choose("model-none");
    expect(h.stored.here!.fallbackModelSelection).toBeNull();
    expect(h.values()).toEqual([["Fallback model", "None"]]);
  });

  test("a model without efforts offers none, and another model starts at its own", async () => {
    const h = harness();
    await h.open();
    await h.choose("effort");
    await h.choose("effort-high");
    await h.choose("model");
    expect(h.labels()).toContain("Codex · GPT-5.5");
    await h.choose("model-claudeAgent/tiny");
    expect(h.stored.here!.fallbackModelSelection).toEqual({
      instanceId: "claudeAgent",
      model: "tiny",
    });
    expect(h.values()).toEqual([["Fallback model", "Claude · Tiny"]]);
  });

  test("choosing the same model again keeps its effort", async () => {
    const h = harness();
    await h.open();
    await h.choose("effort");
    await h.choose("effort-high");
    await h.choose("model");
    await h.choose("model-claudeAgent/haiku");
    expect(h.values()[1]).toEqual(["Effort", "High"]);
  });

  test("an effort keeps, and the page then shows, what another client set beside it", async () => {
    const h = harness();
    await h.open();
    await h.choose("effort");
    const theirs = {
      ...HAIKU,
      options: [
        { id: "effort", value: "low" },
        { id: "fast", value: true },
      ],
    };
    h.stored.here!.fallbackModelSelection = theirs;
    await h.choose("effort-high");
    const both = {
      ...HAIKU,
      options: [
        { id: "fast", value: true },
        { id: "effort", value: "high" },
      ],
    };
    expect(h.stored.here!.fallbackModelSelection).toEqual(both);
    // Choosing its model again keeps what is stored, so the page writes what it shows.
    await h.choose("model");
    await h.choose("model-claudeAgent/haiku");
    expect(h.stored.here!.fallbackModelSelection).toEqual(both);
    expect(h.values()[1]).toEqual(["Effort", "High"]);
  });

  test("the model shown after a save is the one stored", async () => {
    const h = harness();
    await h.open();
    await h.choose("model");
    // Another client gave the same model an effort since.
    h.stored.here!.fallbackModelSelection = {
      ...HAIKU,
      options: [{ id: "effort", value: "high" }],
    };
    await h.choose("model-claudeAgent/haiku");
    expect(h.values()[1]).toEqual(["Effort", "High"]);
  });

  test("a read asked before a save does not show the old model over it", async () => {
    const h = harness();
    await h.open();
    const release = h.holdRead();
    h.section.machinesChanged!();
    await h.flush();
    await h.choose("model");
    await h.choose("model-none");
    release();
    await h.flush();
    expect(h.values()).toEqual([["Fallback model", "None"]]);
  });

  test("an effort is not saved once another client chose another model", async () => {
    const h = harness();
    await h.open();
    await h.choose("effort");
    const theirs = { instanceId: "claudeAgent", model: "tiny" };
    h.stored.here!.fallbackModelSelection = theirs;
    await h.choose("effort-high");
    await h.flush();
    expect(h.stored.here!.fallbackModelSelection).toEqual(theirs);
    expect(h.statuses.at(-1)).toContain("Could not save the fallback model");
    expect(h.values()).toEqual([["Fallback model", "Claude · Tiny"]]);
  });

  test("efforts listed for one model are refused once the page shows another", async () => {
    const h = harness();
    await h.open();
    await h.choose("effort");
    h.stored.here!.fallbackModelSelection = { instanceId: "claudeAgent", model: "tiny" };
    h.section.machinesChanged!();
    await h.flush();
    expect(h.labels()).toEqual(["Low", "Medium", "High"]);
    await h.choose("effort-high");
    expect(h.asked.filter((call) => call.startsWith("hal-c2.writeSettings"))).toEqual([]);
    expect(h.statuses.at(-1)).toContain("Could not save the fallback model");
    expect(h.values()).toEqual([["Fallback model", "Claude · Tiny"]]);
  });

  test("Escape leaves a list without a choice, then the page", async () => {
    const h = harness();
    await h.open();
    await h.choose("model");
    expect(h.section.back!()).toBe(true);
    expect(h.values()[0]).toEqual(["Fallback model", "Claude · Haiku"]);
    expect(h.section.back!()).toBe(false);
  });

  test("another machine's is read and saved there, from its own models", async () => {
    const h = harness({ peer: true });
    await h.open();
    await h.choose("machine");
    expect(h.values()).toEqual([
      ["Machine", "laptop"],
      ["Fallback model", "None"],
    ]);
    await h.choose("model");
    expect(h.labels()).toEqual(["None", "Claude · Haiku", "Claude · Tiny"]);
    await h.choose("model-claudeAgent/tiny");
    expect(h.stored.laptop!.fallbackModelSelection).toMatchObject({ model: "tiny" });
    expect(h.stored.here!.fallbackModelSelection).toEqual(HAIKU);
  });

  test("a refused save says so and shows what is stored", async () => {
    const h = harness();
    await h.open();
    h.refuse("the settings file is read-only");
    await h.choose("model");
    await h.choose("model-none");
    await h.flush();
    expect(h.statuses.at(-1)).toContain("the settings file is read-only");
    expect(h.values()[0]).toEqual(["Fallback model", "Claude · Haiku"]);
  });

  test("accounts that cannot be read leave the choice of none", async () => {
    const h = harness({ listing: () => Promise.reject(new Error("offline")) });
    await h.open();
    expect(h.statuses).toEqual(["Could not list the models: offline"]);
    expect(h.values()).toEqual([["Fallback model", "claudeAgent · haiku"]]);
    await h.choose("model");
    expect(h.labels()).toEqual(["None"]);
  });
});
