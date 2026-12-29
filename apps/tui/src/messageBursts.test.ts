import { expect, test } from "bun:test";

import { burstAt } from "./messageBursts.ts";
import type { TimelineRow } from "./timeline.ts";

const row = (id: string, fields: Record<string, unknown> = {}) =>
  ({
    kind: "message",
    id,
    message: { id, role: "user", text: id, ...fields },
  }) as never as TimelineRow;

/** `a` and `b` one after the other, `b` with these fields: do they stand together? */
const together = (fields: Record<string, unknown>) => {
  const rows = [row("a"), row("b", fields)];
  expect(burstAt(rows, 0).continues).toBe(burstAt(rows, 1).after !== null);
  return burstAt(rows, 0).continues;
};

test("a burst is the user's own sent messages with nothing between them", () => {
  const rows = [row("a"), row("b"), row("c")];
  expect(
    rows.map((_, at) => [burstAt(rows, at).after?.id ?? null, burstAt(rows, at).continues]),
  ).toEqual([
    [null, true],
    ["a", true],
    ["b", false],
  ] as never);
});

test("a reply, someone else, the queue, a send on its way and a new session part messages", () => {
  expect(together({})).toBe(true);
  expect(together({ role: "assistant" })).toBe(false);
  expect(together({ sentByOther: { kind: "automation", taskId: "task-1", prefix: "" } })).toBe(
    false,
  );
  expect(together({ senderThreadId: "t2" })).toBe(false);
  expect(together({ sentByHalC2: true })).toBe(false);
  expect(together({ queued: true })).toBe(false);
  expect(together({ outgoing: true })).toBe(false);
  expect(together({ startsSession: true })).toBe(false);
});
