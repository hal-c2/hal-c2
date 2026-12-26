import { describe, expect, it } from "bun:test";

import { createContextFeature } from "./context.ts";
import type { FeatureKit } from "./kit.ts";

type Menu = { options: Array<{ label: string; value: string }>; onChoose: (value: string) => void };

/** The context feature over `state`, with what it attached and said. */
function start(state: Record<string, unknown>, terminalText = "", to = "prompt") {
  const menus: Menu[] = [];
  const asks: Array<{ onSubmit: (note: string) => void }> = [];
  const records: Array<Record<string, unknown>> = [];
  const statuses: Array<[string, string]> = [];
  const feature = createContextFeature({
    state: new Map(Object.entries(state)),
    terminalText: () => terminalText,
    menu: (spec: Menu) => menus.push(spec),
    ask: (spec: { onSubmit: (note: string) => void }) => asks.push(spec),
    status: (text: string, kind: string) => statuses.push([kind, text]),
    addContext: (record: Record<string, unknown>) => (records.push(record), to),
  } as unknown as FeatureKit);
  return { feature, menus, asks, records, statuses };
}

/** Adds everything on a terminal's screen. */
function addScreen(lines: ReadonlyArray<string>) {
  const terminal = { open: true, activeId: "t1", tabs: [{ id: "t1", number: 1 }] };
  const run = start({ terminal }, lines.join("\n"));
  run.feature.dispatch("context.terminal", "");
  run.menus[0]!.onChoose(run.menus[0]!.options[0]!.value);
  return { record: run.records[0]!, status: run.statuses[0]! };
}

/** Notes `note` on the only changed line, `line`, of `path`. */
function noteOn(
  note: string,
  line = "+new",
  { path = "a.ts", title = "Changes", to = "prompt" } = {},
) {
  const diff = { open: true, title, files: [{ path, body: `@@ -0,0 +1,1 @@\n${line}` }] };
  const run = start({ diff }, "", to);
  run.feature.dispatch("context.diffNote", "");
  run.menus[0]!.onChoose("0");
  run.asks[0]!.onSubmit(note);
  return { record: run.records[0]!, status: run.statuses[0]! };
}

describe("terminal output over what a message carries", () => {
  it("adds output at the limit whole", () => {
    // 64 lines of 999 and their breaks are 63,999 characters; the first has one more.
    const lines = ["y".repeat(1000), ...Array<string>(63).fill("x".repeat(999))];
    const { record, status } = addScreen(lines);
    expect(record.text).toBe(lines.join("\n"));
    expect((record.text as string).length).toBe(64_000);
    expect(record).toMatchObject({ lineStart: 0, lineEnd: 63 });
    expect(status).toEqual(["success", "Added 64 terminal lines to the prompt."]);
  });

  it("cuts longer output, marks the cut and says so", () => {
    const lines = ["y".repeat(1001), ...Array<string>(63).fill("x".repeat(999))];
    const { record, status } = addScreen(lines);
    expect(record.text).toBe(`${lines.join("\n").slice(0, 63_986)}\n… truncated …`);
    expect(record).toMatchObject({ lineStart: 0, lineEnd: 63, label: "Terminal 1 · 64 lines" });
    expect(status).toEqual([
      "warning",
      "Added 64 terminal lines to the prompt. The output was cut to 64,000 characters.",
    ]);
  });

  it("never cuts an emoji in two", () => {
    const { record } = addScreen([`x${"😀".repeat(40_000)}`]);
    expect(record.text).toBe(`x${"😀".repeat(31_992)}\n… truncated …`);
  });

  it("says so too when there are more lines than a chip carries", () => {
    const { record, status } = addScreen(Array.from({ length: 201 }, (_, at) => `line ${at}`));
    expect(record).toMatchObject({ lineStart: 1, lineEnd: 200 });
    expect(status).toEqual([
      "warning",
      "Added 200 terminal lines to the prompt. Lines before them were left out.",
    ]);
  });
});

describe("a diff note over what a message carries", () => {
  it("adds a note and its lines at their limits whole", () => {
    const line = `+${"x".repeat(31_999)}`;
    const { record, status } = noteOn("n".repeat(16_000), line);
    expect(record).toMatchObject({ text: "n".repeat(16_000), diff: line });
    expect(status).toEqual(["success", "Note on a.ts line 1 added to the prompt."]);
  });

  it("cuts them, never through an emoji, and says which", () => {
    const { record, status } = noteOn(`a${"😀".repeat(8_000)}`, `+${"😀".repeat(16_000)}`);
    expect(record.text).toBe(`a${"😀".repeat(7_992)}\n… truncated …`);
    expect(record.diff).toBe(`+${"😀".repeat(15_992)}\n… truncated …`);
    expect(status).toEqual([
      "warning",
      "Note on a.ts line 1 added to the prompt. The note was cut to 16,000 characters. The lines it quotes were cut to 32,000 characters.",
    ]);
  });

  it("still names the answer it goes with", () => {
    const { status } = noteOn("n".repeat(16_001), "+new", { to: "answer" });
    expect(status[1]).toBe(
      "Note on a.ts line 1 added to the answer. The note was cut to 16,000 characters.",
    );
  });

  it("bounds the label and the section it names", () => {
    const { record } = noteOn("why", "+new", { path: "p".repeat(300), title: "t".repeat(300) });
    expect(record.label).toBe("p".repeat(200));
    expect(record.sectionId).toBe("t".repeat(255));
    expect(record.filePath).toBe("p".repeat(300));
  });
});
