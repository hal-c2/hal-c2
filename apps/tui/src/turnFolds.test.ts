import { describe, expect, it } from "bun:test";

import type { OrchestrationMessage, OrchestrationThreadActivity } from "@hal-c2/contracts";
import { deriveTimelineEntries, type TimelineRow } from "./timeline.ts";
import { splitTurns, type TurnItem } from "./turnFolds.ts";

const item = (id: string, by: TurnItem["by"], turnId = "t1", stays = false): TurnItem => ({
  id,
  by,
  turnId,
  stays,
});

const ids = (items: ReadonlyArray<TurnItem>) => items.map(({ id }) => id);
const split = (items: ReadonlyArray<TurnItem>, partial: string | null = null) =>
  splitTurns(items, partial)
    .get("t1")!
    .segments.map(({ steer, hidden, anchorId }) => [steer?.id ?? null, ids(hidden), anchorId]);

describe("the work of a turn", () => {
  it("is split at each steer", () => {
    const steered = [
      item("u", "user"),
      item("w1", "work"),
      item("s1", "steer"),
      item("w2", "work"),
      item("s2", "steer"),
      item("w3", "work"),
      item("a", "agent"),
    ];
    expect(split(steered)).toEqual([
      [null, ["w1"], "w1"],
      ["s1", ["w2"], "w2"],
      ["s2", ["w3"], "w3"],
    ]);
  });

  it("keeps the reply a steer arrived during, and folds the notes before it", () => {
    const steered = [
      item("u", "user"),
      item("note", "agent"),
      item("w1", "work"),
      item("reply", "agent"),
      item("s1", "steer"),
      item("w2", "work"),
      item("a", "agent"),
    ];
    expect(split(steered)).toEqual([
      [null, ["note", "w1"], "note"],
      ["s1", ["w2"], "w2"],
    ]);
  });

  it("is split by a steer loaded before any of it, when earlier work is not loaded", () => {
    const loaded = [item("u", "user"), item("s1", "steer"), item("w2", "work"), item("a", "agent")];
    expect(split(loaded, "t1")).toEqual([
      [null, [], "s1"],
      ["s1", ["w2"], "w2"],
    ]);
    // With all of the turn loaded, a steer before its first output splits nothing.
    expect(split(loaded)).toEqual([[null, ["w2"], "w2"]]);
  });

  it("leaves a handoff out, before its first output and in the middle", () => {
    const handedOff = [
      item("u", "user"),
      item("h1", "handoff"),
      item("w1", "work"),
      item("h2", "handoff"),
      item("w2", "work"),
      item("a", "agent"),
    ];
    expect(split(handedOff)).toEqual([[null, ["w1", "w2"], "w1"]]);
  });

  it("is timed from the message that asked for it, not from a steer before its first output", () => {
    const steered = [item("u", "user"), item("s1", "steer"), item("w1", "work")];
    expect(splitTurns(steered).get("t1")!.startedBy?.id).toBe("u");
  });
});

// Every order of up to five things happening in two turns that overlap, which is how a
// subagent of the first one reports while the second runs.
const KINDS: ReadonlyArray<readonly [TurnItem["by"], string, boolean]> = [
  ["steer", "t1", false],
  ["agent", "t1", false],
  ["work", "t1", false],
  ["work", "t1", true],
  ["steer", "t2", false],
  ["agent", "t2", false],
  ["work", "t2", false],
];

function* orders(length: number): Generator<TurnItem[]> {
  const total = KINDS.length ** length;
  for (let n = 0; n < total; n += 1) {
    let rest = n;
    yield Array.from({ length }, (_, index) => {
      const [by, turnId, stays] = KINDS[rest % KINDS.length]!;
      rest = Math.floor(rest / KINDS.length);
      return item(`i${index}`, by, turnId, stays);
    });
  }
}

const at = (index: number) => new Date(Date.UTC(2026, 5, 19, 0, 0, index)).toISOString();

/** The rows the timeline makes of an order, every turn in it settled. */
const rowsOf = (order: ReadonlyArray<TurnItem>): TimelineRow[] =>
  deriveTimelineEntries(
    order.flatMap(({ id, by, turnId }, index) =>
      by === "work"
        ? []
        : [
            {
              id,
              turnId,
              role: by === "agent" ? "assistant" : "user",
              text: id,
              streaming: false,
              createdAt: at(index),
              updatedAt: at(index),
              ...(by === "steer" ? { intent: "steer" } : {}),
            } as unknown as OrchestrationMessage,
          ],
    ),
    order.flatMap(({ id, by, turnId, stays }, index) =>
      by === "work"
        ? [
            {
              id,
              turnId,
              tone: stays ? "error" : "tool",
              kind: stays ? "runtime.error" : "tool.completed",
              summary: id,
              payload: { itemType: "command_execution", detail: id },
              sequence: index,
              createdAt: at(index),
            } as unknown as OrchestrationThreadActivity,
          ]
        : [],
    ),
  );

describe("in every order of what two turns do", () => {
  it("each item folds with its own turn, after its own steer and before the next", () => {
    for (let length = 1; length <= 5; length += 1) {
      for (const order of orders(length)) {
        const place = new Map(order.map(({ id }, index) => [id, index]));
        const turns = splitTurns(order);
        for (const turnId of ["t1", "t2"]) {
          const own = order.filter((entry) => entry.turnId === turnId);
          const done = own.filter(({ by }) => by !== "steer");
          const turn = turns.get(turnId);
          if (!turn) {
            expect(done).toEqual([]);
            continue;
          }
          const { segments } = turn;
          expect(segments.flatMap(({ items }) => ids(items))).toEqual(ids(done));
          expect(turn.answer).toBe(own.findLast(({ by }) => by === "agent") ?? null);
          segments.forEach((segment, index) => {
            expect(segment.items.length).toBeGreaterThan(0);
            expect(segment.anchorId).toBe(segment.items[0]!.id);
            // Between its steer and the item it stands before, the agent did nothing.
            const before = own[own.indexOf(segment.items[0]!) - 1];
            expect(before?.by === "steer" || index === 0).toBe(true);
            expect(segment.steer).toBe(index === 0 ? null : before!);
            const next = segments[index + 1]?.steer;
            if (next) {
              expect(place.get(segment.items.at(-1)!.id)!).toBeLessThan(place.get(next.id)!);
            }
            for (const kept of segment.items.filter((entry) => !segment.hidden.includes(entry))) {
              const after = own[own.indexOf(kept) + 1];
              expect(
                kept.stays ||
                  kept === turn.answer ||
                  (kept.by === "agent" && after?.by === "steer"),
              ).toBe(true);
            }
          });
        }
      }
    }
  });

  it("the timeline shows each item once, and has one row per fold", () => {
    for (let length = 1; length <= 4; length += 1) {
      for (const order of orders(length)) {
        const rows = rowsOf(order);
        const shown = rows.flatMap((row) => {
          if (row.kind === "missing") return [];
          const inside = row.kind === "turn-fold" ? row.hiddenRows : [row];
          return inside.flatMap((held) =>
            held.kind === "work" ? held.groupedEntries.map(({ id }) => id) : [held.id],
          );
        });
        expect(
          shown.toSorted(),
          order.map(({ by, turnId, stays }) => `${turnId} ${by}${stays ? "!" : ""}`).join(", "),
        ).toEqual(ids(order).toSorted());
        const keys = rows.map(({ id }) => id);
        expect(new Set(keys).size).toBe(keys.length);
        for (const turnId of ["t1", "t2"]) {
          const labels = rows.flatMap((row) =>
            row.kind === "turn-fold" && row.turnId === turnId ? [row.label.split(" ")[0]] : [],
          );
          // The whole turn's time is said once, first.
          expect(labels).toEqual(labels.map((_, index) => (index === 0 ? "Worked" : "Continued")));
        }
      }
    }
  });
});
