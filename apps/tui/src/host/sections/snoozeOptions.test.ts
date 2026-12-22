import { describe, expect, test } from "bun:test";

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

// One machine on the five default options, answering every write.
function harness() {
  let stored: Record<string, unknown> = {};
  let version = 1;
  const writes: Array<Record<string, unknown>> = [];
  const said: Array<[string, string]> = [];
  let asked: ((text: string) => void) | null = null;
  const host = {
    client: {
      mcCall: (method: string, payload: any) => {
        if (method === "hal-c2.readSettings")
          return Promise.resolve({ settings: structuredClone(stored), version });
        writes.push(payload.settings);
        stored = payload.settings;
        version += 1;
        return Promise.resolve();
      },
    },
    store: { setSnoozeOptions: () => {} },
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
  return { section, flush, run, writes, said, fill: (text: string) => asked!(text) };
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
});
