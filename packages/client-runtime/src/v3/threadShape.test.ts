import {
  OrchestrationV2AppThread,
  OrchestrationV2TurnItem,
  type OrchestrationV2ThreadProjection,
} from "@hal-c2/contracts";
import * as Schema from "effect/Schema";
import { describe, expect, it } from "bun:test";

import { applyOrchestrationV2ProjectionEvent } from "../state/orchestrationV2Projection.ts";
import { v2Projection, v2ThreadId } from "../state/orchestrationV2TestFixtures.ts";
import { ThreadShapeFold, type ShapeRow } from "./threadShape.ts";

const thread = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2AppThread))(
  v2Projection.thread,
) as Record<string, unknown>;

const message = (text: string) =>
  Schema.encodeSync(Schema.toCodecJson(OrchestrationV2TurnItem))({
    id: "item-1",
    threadId: v2ThreadId,
    runId: null,
    nodeId: null,
    providerThreadId: null,
    providerTurnId: null,
    nativeItemRef: null,
    parentItemId: null,
    ordinal: 1,
    status: "running",
    title: null,
    startedAt: v2Projection.updatedAt,
    completedAt: null,
    updatedAt: v2Projection.updatedAt,
    type: "assistant_message",
    messageId: "message-1",
    text,
    streaming: true,
  } as unknown as OrchestrationV2TurnItem) as Record<string, unknown>;

function fold(
  items: ReturnType<ThreadShapeFold["events"]>,
  start: OrchestrationV2ThreadProjection,
) {
  return items.reduce<OrchestrationV2ThreadProjection | null>(
    (projection, item) =>
      item.kind === "event"
        ? applyOrchestrationV2ProjectionEvent(projection, item.event)
        : projection,
    start,
  );
}

describe("ThreadShapeFold", () => {
  it("builds the v2 projection from a snapshot split across parts", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const rows: ShapeRow[] = [
      ["thread", v2ThreadId, thread],
      ["turn-item", "item-1", message("Hello")],
    ];
    expect(
      shape.snapshot({ rows: rows.slice(0, 1), part: 0, done: false, offset: 9, at: 1 }),
    ).toEqual([]);
    const [item] = shape.snapshot({ rows: rows.slice(1), part: 1, done: true, offset: 9, at: 1 });

    expect(item?.kind).toBe("snapshot");
    if (item?.kind !== "snapshot") return;
    expect(item.snapshotSequence).toBe(9);
    expect(item.projection.thread.title).toBe(v2Projection.thread.title);
    expect(item.projection.turnItems.map((i) => i.id)).toEqual(["item-1"]);
    expect(item.projection.visibleTurnItems).toHaveLength(1);
  });

  it("gives the events that create a thread read too early as its first snapshot", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    expect(shape.snapshot({ rows: [], part: 0, done: true, offset: 9, at: 1 })).toEqual([]);

    const [created, ...more] = shape.events([
      [10, "thread", v2ThreadId, { s: thread }, 2],
      [11, "turn-item", "item-1", { s: message("Hello") }, 2],
    ]);
    expect(more).toEqual([]);
    expect(created?.kind).toBe("snapshot");
    if (created?.kind !== "snapshot") return;
    expect(created.snapshotSequence).toBe(11);
    expect(created.projection.turnItems.map((item) => item.id)).toEqual(["item-1"]);

    // From here on it streams like any other.
    const next = shape.events([[12, "turn-item", "item-1", { s: message("Hello again") }, 3]]);
    expect(next.map((item) => item.kind)).toEqual(["event"]);
  });

  it("turns streamed text patches into upserts the existing reducer applies", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const [snapshot] = shape.snapshot({
      rows: [
        ["thread", v2ThreadId, thread],
        ["turn-item", "item-1", message("Hel")],
      ],
      part: 0,
      done: true,
      offset: 1,
      at: 1,
    });
    if (snapshot?.kind !== "snapshot") throw new Error("expected snapshot");

    const items = shape.events([
      [2, "turn-item", "item-1", { a: { text: "lo" } }, Date.parse("2026-06-20T00:00:01Z")],
      [
        3,
        "turn-item",
        "item-1",
        { a: { text: ", world" }, s: { status: "completed" } },
        Date.parse("2026-06-20T00:00:02Z"),
      ],
    ]);

    expect(items.map((i) => (i.kind === "event" ? [i.sequence, i.event.type] : i.kind))).toEqual([
      [2, "turn-item.updated"],
      [3, "turn-item.updated"],
    ]);
    const projection = fold(items, snapshot.projection);
    const [turnItem] = projection?.turnItems ?? [];
    expect(turnItem?.type === "assistant_message" && turnItem.text).toBe("Hello, world");
    expect(turnItem?.status).toBe("completed");
  });

  it("applies a catch-up that overlaps what it already holds once, and resumes from it", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const [snapshot] = shape.snapshot({
      rows: [
        ["thread", v2ThreadId, thread],
        ["turn-item", "item-1", message("Hel")],
      ],
      part: 0,
      done: true,
      offset: 1,
      at: 1,
    });
    if (snapshot?.kind !== "snapshot") throw new Error("expected snapshot");
    expect(shape.resumes(1)).toBe(true);

    const first = shape.events([[2, "turn-item", "item-1", { a: { text: "lo" } }, 2]]);
    const again = shape.events([
      [2, "turn-item", "item-1", { a: { text: "lo" } }, 2],
      [3, "turn-item", "item-1", { a: { text: "!" } }, 3],
    ]);

    expect(again.map((i) => (i.kind === "event" ? i.sequence : i.kind))).toEqual([3]);
    const [turnItem] = fold([...first, ...again], snapshot.projection)?.turnItems ?? [];
    expect(turnItem?.type === "assistant_message" && turnItem.text).toBe("Hello!");
    expect(shape.resumes(3)).toBe(true);
    expect(shape.resumes(2)).toBe(false);
    expect(shape.resumes(undefined)).toBe(false);
  });

  it("skips an entity kind it does not know and applies the events after it", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const [snapshot] = shape.snapshot({
      rows: [
        ["thread", v2ThreadId, thread],
        ["turn-item", "item-1", message("Hel")],
      ],
      part: 0,
      done: true,
      offset: 1,
      at: 1,
    });
    if (snapshot?.kind !== "snapshot") throw new Error("expected snapshot");

    const items = shape.events([
      [2, "hologram", "hologram-1", { s: { id: "hologram-1", depth: 3 } }, 2],
      [3, "turn-item", "item-1", { a: { text: "lo" } }, 3],
    ]);

    expect(items.map((i) => (i.kind === "event" ? i.sequence : i.kind))).toEqual([3]);
    const [turnItem] = fold(items, snapshot.projection)?.turnItems ?? [];
    expect(turnItem?.type === "assistant_message" && turnItem.text).toBe("Hello");
  });

  it("a deleted thread becomes the v2 delete event", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    shape.snapshot({
      rows: [["thread", v2ThreadId, thread]],
      part: 0,
      done: true,
      offset: 1,
      at: 1,
    });
    const [item] = shape.events([
      [
        2,
        "thread",
        v2ThreadId,
        { s: { deletedAt: "2026-06-21T00:00:00.000Z" } },
        Date.parse("2026-06-21T00:00:00Z"),
      ],
    ]);
    expect(item?.kind === "event" && item.event.type).toBe("thread.deleted");
  });
});

describe("ThreadShapeFold deletes", () => {
  it("a deleted provider session becomes the v2 detach event and leaves the projection", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    shape.snapshot({
      rows: [["thread", v2ThreadId, thread]],
      part: 0,
      done: true,
      offset: 1,
      at: 1,
    });
    const [item] = shape.events([
      [2, "provider-session", "ps-1", { d: true }, Date.parse("2026-06-21T00:00:00Z")],
    ]);
    expect(item?.kind === "event" && item.event.type).toBe("provider-session.detached");
  });
});

describe("ThreadShapeFold order", () => {
  it("updates keep an entity's place in creation order", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const item = (id: string, ordinal: number) => ({ ...message("x"), id, ordinal });
    shape.snapshot({
      rows: [
        ["thread", v2ThreadId, thread],
        ["turn-item", "a", item("a", 1)],
        ["turn-item", "b", item("b", 2)],
      ],
      part: 0,
      done: true,
      offset: 1,
      at: 1,
    });
    shape.events([[2, "turn-item", "a", { a: { text: "y" } }, 2]]);
    const [snapshot] = shape.snapshot({ rows: [], part: 1, done: true, offset: 2, at: 2 });
    expect(snapshot?.kind === "snapshot" && snapshot.projection.turnItems.map((i) => i.id)).toEqual(
      ["a", "b"],
    );
  });
});

describe("ThreadShapeFold turn item order", () => {
  it("shows turn items by ordinal whatever order the rows arrive in", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const item = (id: string, ordinal: number) => ({ ...message("x"), id, ordinal });
    const [snapshot] = shape.snapshot({
      rows: [
        ["thread", v2ThreadId, thread],
        ["turn-item", "late", item("late", 2)],
        ["turn-item", "first", item("first", 0)],
        ["turn-item", "middle", item("middle", 1)],
      ],
      part: 0,
      done: true,
      offset: 1,
      at: 1,
    });
    expect(
      snapshot?.kind === "snapshot" &&
        snapshot.projection.visibleTurnItems.map((row) => row.item.id),
    ).toEqual(["first", "middle", "late"]);
  });
});

describe("ThreadShapeFold window", () => {
  const older = (ordinal: number): ShapeRow => [
    "turn-item",
    `item-${ordinal}`,
    { ...message(`Turn ${ordinal}`), id: `item-${ordinal}`, ordinal },
  ];

  it("says where the window starts, and grows it with the page that arrives", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const [first] = shape.snapshot({
      rows: [["thread", v2ThreadId, thread], older(5), older(6)],
      part: 0,
      done: true,
      offset: 9,
      at: 1,
      floor: 3,
    });
    expect(first).toMatchObject({ historyCursor: "3", hasMoreHistory: true });

    // A page is the runs before the window, in as many parts as the MC sends.
    expect(shape.page({ rows: [older(2)], done: false, offset: 9, floor: 1 })).toEqual([]);
    const [grown] = shape.page({
      rows: [older(1), older(5)],
      done: true,
      offset: 9,
      floor: null,
    });
    expect(grown).toMatchObject({ historyCursor: null, hasMoreHistory: false });
    if (grown?.kind !== "snapshot") throw new Error("expected a snapshot");
    // Rows the window already held are not doubled, and the thread reads oldest first.
    expect(grown.projection.turnItems.map((item) => item.id)).toEqual([
      "item-1",
      "item-2",
      "item-5",
      "item-6",
    ]);
  });

  it("says how much of the run it starts inside is missing, and takes a page of that run", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const cut = { run: "run-3", from: 20, keep: ["item-1"], items: 2 };
    const [first] = shape.snapshot({
      // The subagent that opened the run is held though the window starts after it.
      rows: [["thread", v2ThreadId, thread], older(1), older(4), older(5)],
      part: 0,
      done: true,
      offset: 9,
      at: 1,
      floor: 3,
      cut,
    });
    expect(first).toMatchObject({
      historyCursor: "3",
      hasMoreHistory: true,
      partialRun: { runId: "run-3", missingItems: 2 },
    });
    shape.events([[10, "turn-item", "item-1", { s: { title: "after the snapshot" } }, 2]]);

    const [grown] = shape.page({
      rows: [older(1), older(2), older(3)],
      done: true,
      offset: 9,
      floor: 3,
    });
    if (grown?.kind !== "snapshot") throw new Error("expected a snapshot");
    // The run is whole and in the order it ran; the held row keeps its later value.
    expect(grown).toMatchObject({ historyCursor: "3", hasMoreHistory: true });
    expect(grown).not.toHaveProperty("partialRun");
    expect(grown.projection.turnItems.map((item) => [item.id, item.title])).toEqual([
      ["item-1", "after the snapshot"],
      ["item-2", null],
      ["item-3", null],
      ["item-4", null],
      ["item-5", null],
    ]);
  });

  it("stamps a page snapshot with the newest offset seen, never an older one", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    shape.snapshot({
      rows: [["thread", v2ThreadId, thread], older(5)],
      part: 0,
      done: true,
      offset: 40,
      at: 1,
      floor: 3,
    });
    shape.events([[42, "hologram", "hologram-1", { s: { id: "hologram-1" } }, 2]]);
    // The page was cut at offset 41, before event 42 reached the fold.
    const [grown] = shape.page({ rows: [older(1)], done: true, offset: 41, floor: null });
    expect(grown).toMatchObject({ kind: "snapshot", snapshotSequence: 42 });
  });

  it("takes the window's floor from the last part, falling back to the first", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    shape.snapshot({
      rows: [["thread", v2ThreadId, thread]],
      part: 0,
      done: false,
      offset: 9,
      at: 1,
      floor: 3,
    });
    const [last] = shape.snapshot({ rows: [], part: 1, done: true, offset: 9, at: 1, floor: 2 });
    expect(last).toMatchObject({ historyCursor: "2" });

    shape.snapshot({
      rows: [["thread", v2ThreadId, thread]],
      part: 0,
      done: false,
      offset: 9,
      at: 1,
      floor: 3,
    });
    const [fallback] = shape.snapshot({ rows: [], part: 1, done: true, offset: 9, at: 1 });
    expect(fallback).toMatchObject({ historyCursor: "3" });
  });

  it("leaves the history meta off a thread that has no window", () => {
    const shape = new ThreadShapeFold(v2ThreadId);
    const [item] = shape.snapshot({
      rows: [["thread", v2ThreadId, thread]],
      part: 0,
      done: true,
      offset: 9,
      at: 1,
    });
    expect(item).not.toHaveProperty("historyCursor");
    expect(item).not.toHaveProperty("hasMoreHistory");
  });
});
