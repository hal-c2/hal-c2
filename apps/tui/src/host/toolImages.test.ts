import { describe, expect, it } from "bun:test";
import type { OrchestrationThread } from "@hal-c2/contracts";

import type { FoldableRow, TimelineRow } from "../timeline.ts";
import { THEME } from "../theme.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW } from "./timelineState.ts";
import { imageGroup } from "./toolImages.ts";

const ROOT = "/home/dev/shop";
const AT = "2026-12-28T09:59:00.000Z";

const view = (name: string, viewed = true) => ({
  id: `view-${name}`,
  type: "dynamic_tool",
  toolName: "Read",
  status: "completed",
  input: {},
  ...(viewed ? { viewedImagePath: `${ROOT}/${name}` } : {}),
  attachments: [
    { type: "image", id: name, name: "tool-image-1", mimeType: "image/png", sizeBytes: 0 },
  ],
});

const work = (id: string, items: ReadonlyArray<Record<string, unknown>>) =>
  ({
    kind: "work",
    id,
    createdAt: AT,
    groupedEntries: items.map((item) => ({ item })),
  }) as unknown as FoldableRow;

const fold = (hiddenRows: ReadonlyArray<FoldableRow>): TimelineRow => ({
  kind: "turn-fold",
  id: "fold",
  turnId: "run-1",
  createdAt: AT,
  label: "Worked for 5s",
  hiddenRows,
  missing: 0,
});

const names = (rows: ReadonlyArray<TimelineRow>, id: string, folded: boolean) => {
  const group = imageGroup(rows, id, () => folded, ROOT);
  return group && { names: group.images.map(({ name }) => name), index: group.index };
};

describe("the images shown together with one", () => {
  const rows = [
    fold([work("w1", [view("a.png"), view("shot", false)]), work("w2", [view("b.png")])]),
  ];

  it("are all the agent opened, below folded work", () => {
    expect(names(rows, "b.png", true)).toEqual({ names: ["a.png", "b.png"], index: 1 });
    // A screenshot a tool returned is not drawn there.
    expect(names(rows, "shot", true)).toBeNull();
  });

  it("are those of the calls beside it, in work that is open", () => {
    expect(names(rows, "shot", false)).toEqual({ names: ["a.png", "tool-image-1"], index: 1 });
    expect(names(rows, "b.png", false)).toEqual({ names: ["b.png"], index: 0 });
  });
});

describe("the images below folded work", () => {
  const drawn = (count: number, draws: boolean) => {
    const files = Array.from({ length: count }, (_, index) => `${index + 1}.png`);
    const { items } = buildTimelineState({
      detail: {
        id: "thread-1",
        messages: [
          { id: "m1", role: "assistant", text: "Done.", turnId: "run-1", createdAt: `${AT}1` },
        ],
        checkpoints: [],
        proposedPlans: [],
        activities: files.map((name) => ({
          id: `view-${name}`,
          tone: "tool",
          kind: "tool.completed",
          summary: "Read",
          payload: { itemType: "dynamic_tool_call", turnItem: view(name) },
          turnId: "run-1",
          createdAt: AT,
        })),
        latestTurn: { turnId: "run-1", state: "completed", startedAt: AT, completedAt: AT },
        session: { status: "ready" },
      } as unknown as OrchestrationThread,
      hasOlderTurns: false,
      loadingOlderTurns: false,
      approvalCount: 0,
      view: EMPTY_TIMELINE_VIEW,
      paneWidth: 80,
      nowMs: Date.parse(AT),
      palette: THEME,
      emptyHint: "",
      workspaceRoot: ROOT,
      attachments: (id) => ({
        link: { state: "ready", url: `http://mc.test/${id}` },
        image: null,
        draws,
      }),
    });
    return items.find((item) => item.kind === "fold")!.lines.slice(1);
  };
  const text = (line: ReturnType<typeof drawn>[number]) =>
    line.text.chunks.map((chunk) => chunk.text).join("");

  it("go by their path and link where the terminal draws none", () => {
    expect(drawn(2, false).map(text)).toEqual([
      "▣ 1.png  http://mc.test/1.png",
      "▣ 2.png  http://mc.test/2.png",
    ]);
  });

  it("are four at most, and the last line opens the next", () => {
    const lines = drawn(6, true);
    expect(lines.flatMap(({ tiles }) => (tiles ?? []).map(({ name }) => name))).toEqual([
      "1.png",
      "2.png",
      "3.png",
      "4.png",
    ]);
    expect(text(lines.at(-1)!)).toBe("… 2 more images");
    expect(lines.at(-1)).toMatchObject({ action: "image.open", payload: { id: "5.png" } });
  });
});
