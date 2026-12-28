// A page's wide lines slide sideways with ←/→: they stop at either end, and a page opened
// again starts at its left edge.
import { describe, expect, it } from "bun:test";

import { DEFAULT_KEY_NAMES } from "../keymap.ts";
import {
  createSettingsSections,
  dropCells,
  NO_SETTINGS_SECTION,
  type SectionItem,
  type TuiSettingsSectionState,
} from "./settingsSections.ts";

describe("dropCells", () => {
  it("drops display columns without splitting a wide character", () => {
    expect(dropCells("abcdef", 2)).toBe("cdef");
    // 漢 takes two columns: dropping one of them drops it whole.
    expect(dropCells("漢字ab", 1)).toBe("字ab");
    expect(dropCells("漢字ab", 2)).toBe("字ab");
    expect(dropCells("abc", 9)).toBe("");
  });
});

const WIDE = `${"x".repeat(60)}END`;

function wideSections() {
  let state: TuiSettingsSectionState = NO_SETTINGS_SECTION;
  const sections = createSettingsSections({
    client: {} as never,
    machines: { follow: () => {} } as never,
    store: {} as never,
    mode: () => "section",
    setMode: () => {},
    restingMode: () => "compose",
    pane: () => ({ width: 34, rows: 20 }),
    copyToClipboard: undefined,
    openThread: () => {},
    now: () => 0,
    publish: (next) => {
      state = next;
    },
    openChanged: () => {},
    keyName: DEFAULT_KEY_NAMES,
  });
  const items: SectionItem[] = [
    { kind: "heading", text: WIDE, scroll: true },
    { kind: "row", id: "wide", label: WIDE, scroll: true },
  ];
  sections.register("wide", () => ({
    id: "wide",
    open: () => {},
    page: () => ({ title: "Wide", items }),
  }));
  sections.register("other", () => ({
    id: "other",
    open: () => {},
    page: () => ({ title: "Other", items: [] }),
  }));
  const press = (action: string) => sections.dispatch(action, null);
  const heading = () => state.lines.find((line) => line.includes("x") || line.includes("END"))!;
  return { sections, press, heading };
}

describe("sideways scrolling", () => {
  it("slides right to the end and left back to the start, no further either way", () => {
    const { sections, press, heading } = wideSections();
    sections.dispatch("section.open", { id: "wide" });
    expect(heading()).toMatch(/^ {3}x+›$/);

    for (let step = 0; step < 10; step += 1) press("section.scrollRight");
    expect(heading()).toContain("END");
    expect(heading()).toMatch(/^ {2}‹.*END$/);

    for (let step = 0; step < 10; step += 1) press("section.scrollLeft");
    expect(heading()).toMatch(/^ {3}x+›$/);
    // Clamped at the start: one more Right moves by one step, not by the extra Lefts.
    press("section.scrollRight");
    expect(heading()).toMatch(/^ {2}‹x+›$/);
  });

  it("starts a page opened again at its left edge", () => {
    const { sections, press, heading } = wideSections();
    sections.dispatch("section.open", { id: "wide" });
    press("section.scrollRight");
    press("section.scrollRight");
    expect(heading()).toMatch(/^ {2}‹/);

    sections.dispatch("section.open", { id: "other" });
    sections.dispatch("section.open", { id: "wide" });
    expect(heading()).toMatch(/^ {3}x+›$/);
  });
});
