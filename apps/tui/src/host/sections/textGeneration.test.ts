import { describe, expect, test } from "bun:test";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import type { Machine } from "./shared.ts";
import { textGenerationSection } from "./textGeneration.ts";

const MACHINE: Machine = {
  id: "here",
  label: "here",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

// One machine whose stored settings the test holds, answering writes only when told.
function harness() {
  let stored: Record<string, unknown> = { threadTitleInstructions: "Old." };
  let version = 1;
  const writes: Array<() => void> = [];
  let asked: ((text: string) => void) | null = null;
  const host = {
    client: {
      mcCall: (method: string, payload: any) => {
        if (method === "hal-c2.readSettings")
          return Promise.resolve({ settings: structuredClone(stored), version });
        return new Promise<void>((resolve) =>
          writes.push(() => {
            stored = payload.settings;
            version += 1;
            resolve();
          }),
        );
      },
    },
    store: { getState: () => ({ shell: { machines: [MACHINE], projects: [] } }) },
    machines: async () => [MACHINE],
    refresh: () => {},
    status: () => {},
    ask: (_field: unknown, submit: (text: string) => void) => (asked = submit),
    track: <T>(promise: T) => promise,
  } as unknown as SectionHost;
  const section = textGenerationSection(host);
  const flush = async () => {
    for (let i = 0; i < 12; i += 1) await Promise.resolve();
  };
  const row = (id: string) =>
    section
      .page()
      .items.find(
        (item): item is Extract<SectionItem, { kind: "row" }> =>
          item.kind === "row" && item.id === id,
      )!;
  return { section, flush, row, writes, fill: (text: string) => asked!(text) };
}

describe("text generation settings", () => {
  test("a reload while a save is in flight keeps showing the typed instructions", async () => {
    const h = harness();
    h.section.open(undefined);
    await h.flush();
    h.row("instructions").run?.();
    h.fill("New.");
    await h.flush();
    // Another machine joins while the write is unanswered: the page reloads.
    h.section.machinesChanged?.();
    await h.flush();
    expect(h.row("instructions").value).toBe("New.");
    h.writes.shift()!();
    await h.flush();
    expect(h.row("instructions").value).toBe("New.");
  });
});
