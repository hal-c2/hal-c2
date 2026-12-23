import { describe, expect, test } from "bun:test";

import { DEFAULT_SNOOZE_OPTIONS, type SnoozeOption } from "@hal-c2/contracts";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import type { Machine } from "./shared.ts";
import { snoozeOptionsSection } from "./snoozeOptions.ts";

const MACHINE: Machine = {
  id: "here",
  label: "here",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

// One machine on the five default options, answering every write, or refusing
// them with `refuse`; `elsewhere` changes what it holds as another device would.
function harness() {
  let stored: Record<string, unknown> = {};
  let version = 1;
  let refuse: string | null = null;
  const writes: Array<Record<string, unknown>> = [];
  const said: Array<[string, string]> = [];
  const menus: Array<ReadonlyArray<SnoozeOption>> = [];
  let asked: ((text: string) => void) | null = null;
  const host = {
    client: {
      mcCall: (method: string, payload: any) => {
        if (method === "hal-c2.readSettings")
          return Promise.resolve({ settings: structuredClone(stored), version });
        if (refuse !== null) return Promise.reject(new Error(refuse));
        writes.push(payload.settings);
        stored = payload.settings;
        version += 1;
        return Promise.resolve();
      },
    },
    store: { setSnoozeOptions: (options: ReadonlyArray<SnoozeOption>) => menus.push(options) },
    machines: async () => [MACHINE],
    refresh: () => {},
    status: (text: string, tone: string) => said.push([text, tone]),
    ask: (_field: unknown, submit: (text: string) => void) => (asked = submit),
    track: <T>(promise: T) => promise,
  } as unknown as SectionHost;
  const section = snoozeOptionsSection(host);
  const flush = async () => {
    for (let i = 0; i < 12; i += 1) await Promise.resolve();
  };
  const run = (label: string) =>
    section
      .page()
      .items.find(
        (item): item is Extract<SectionItem, { kind: "row" }> =>
          item.kind === "row" && item.label === label,
      )!.run!();
  return {
    section,
    flush,
    run,
    writes,
    said,
    menus,
    fill: (text: string) => asked!(text),
    refuse: (why: string) => (refuse = why),
    elsewhere: (options: ReadonlyArray<SnoozeOption>) => {
      stored = { ...stored, snoozeOptions: options };
      version += 1;
    },
  };
}

describe("snooze options settings", () => {
  test("an option already kept is not added again", async () => {
    const h = harness();
    h.section.open(undefined);
    await h.flush();
    h.run("Add a snooze option");
    h.fill("In 1 hour");
    await h.flush();
    expect(h.writes).toEqual([]);
    expect(h.said.at(-1)).toEqual(["In 1 hour is already a snooze option.", "error"]);
  });

  test("a row is not changed to an option another row holds", async () => {
    const h = harness();
    h.section.open(undefined);
    await h.flush();
    h.run("In 1 hour");
    h.fill("In 3 hours");
    await h.flush();
    expect(h.writes).toEqual([]);
    expect(h.said.at(-1)).toEqual(["In 3 hours is already a snooze option.", "error"]);
  });

  test("a refused save leaves the snooze menus on what the MC holds", async () => {
    const h = harness();
    h.section.open(undefined);
    await h.flush();
    h.refuse("disk full");
    h.run("Add a snooze option");
    h.fill("In 2 hours");
    await h.flush();
    expect(h.writes).toEqual([]);
    expect(h.menus).toEqual([]);
    expect(h.said.at(-1)).toEqual(["Could not save the snooze options: disk full", "error"]);
    // The page is back on what the MC holds too.
    expect(
      h.section.page().items.some((item) => "label" in item && item.label === "In 2 hours"),
    ).toBe(false);
  });

  test("a saved change reaches the snooze menus", async () => {
    const h = harness();
    h.section.open(undefined);
    await h.flush();
    h.run("Add a snooze option");
    h.fill("In 2 hours");
    await h.flush();
    expect(h.menus).toEqual([[...DEFAULT_SNOOZE_OPTIONS, { kind: "after", minutes: 120 }]]);
  });

  test("an option is not reported added once another device filled the list", async () => {
    const h = harness();
    h.section.open(undefined);
    await h.flush();
    h.run("Add a snooze option");
    h.elsewhere([
      ...DEFAULT_SNOOZE_OPTIONS,
      { kind: "after", minutes: 240 },
      { kind: "after", minutes: 300 },
      { kind: "after", minutes: 360 },
    ]);
    h.fill("In 2 hours");
    await h.flush();
    expect(h.writes).toEqual([]);
    expect(h.said.at(-1)).toEqual([
      "Could not save the snooze options: No more than 8 snooze options can be kept.",
      "error",
    ]);
  });

  test("an option another device removed is not reported changed", async () => {
    const h = harness();
    h.section.open(undefined);
    await h.flush();
    h.run("In 1 hour");
    h.elsewhere(DEFAULT_SNOOZE_OPTIONS.slice(1));
    h.fill("In 2 hours");
    await h.flush();
    expect(h.writes).toEqual([]);
    expect(h.said.at(-1)).toEqual([
      "Could not save the snooze options: That option was changed elsewhere; nothing was saved.",
      "error",
    ]);
  });

  test("a reset is offered only while the MC holds a list of its own", async () => {
    const h = harness();
    const resettable = () =>
      h.section.page().items.some((item) => "id" in item && item.id === "reset");
    h.section.open(undefined);
    await h.flush();
    expect(resettable()).toBe(false);
    h.run("Add a snooze option");
    h.fill("In 2 hours");
    await h.flush();
    expect(resettable()).toBe(true);
    h.run("Reset to the defaults");
    await h.flush();
    expect(h.writes.at(-1)).toEqual({});
    expect(resettable()).toBe(false);
  });
});
