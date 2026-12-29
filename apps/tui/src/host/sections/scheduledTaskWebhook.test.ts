import { describe, expect, test } from "bun:test";
import type { ScheduledTask, ScheduledTaskWebhookFilter } from "@hal-c2/contracts";

import {
  editedFilters,
  editedGrouping,
  filterText,
  groupingProblem,
  NO_WEBHOOK_EDITS,
  parseFilter,
  webhookUpsert,
} from "./scheduledTaskWebhook.ts";

const filter = (path: string, value: string): ScheduledTaskWebhookFilter => ({
  path,
  op: "equals",
  value,
});
const hook = (...filters: ScheduledTaskWebhookFilter[]) =>
  ({ type: "webhook", filters }) as ScheduledTask["schedule"];

describe("a webhook filter as text", () => {
  test.each([
    ["body.action equals opened", { path: "body.action", op: "equals", value: "opened" }],
    [
      "body.title startsWith Fix the  build",
      { path: "body.title", op: "startsWith", value: "Fix the  build" },
    ],
    [
      "body.action in opened, reopened",
      { path: "body.action", op: "in", value: ["opened", "reopened"] },
    ],
    ["headers.x-hub exists", { path: "headers.x-hub", op: "exists" }],
  ] as const)("%s reads and shows as written", (text, expected) => {
    expect(parseFilter(text)).toEqual({ filter: expected as ScheduledTaskWebhookFilter });
    expect(filterText(expected as ScheduledTaskWebhookFilter)).toBe(text);
  });

  test.each([
    "body.action",
    "body.action is opened",
    "action equals opened",
    "body..action equals opened",
    "body.action equals",
    "body.action in ,",
    "body.action exists opened",
  ])("%s is refused", (text) => {
    expect(parseFilter(text)).toHaveProperty("problem");
  });

  // Each of these is a different filter to the MC from the one without the spaces or quotes.
  test.each([
    [" opened", 'body.a equals " opened"'],
    ["opened  ", 'body.a equals "opened  "'],
    [" ", 'body.a equals " "'],
    ["", 'body.a equals ""'],
    ['"quoted"', String.raw`body.a equals "\"quoted\""`],
    ['say "hi"', 'body.a equals say "hi"'],
  ])("the value %j is shown so that reading it gives it back", (value, text) => {
    expect(filterText(filter("body.a", value))).toBe(text);
    expect(parseFilter(`  ${text}  `)).toEqual({ filter: filter("body.a", value) });
  });

  test("a value that only starts with a quote is read as written", () => {
    expect(parseFilter('body.a equals "opened')).toEqual({ filter: filter("body.a", '"opened') });
  });

  test("another client's filter is shown without its escape sequences", () => {
    expect(filterText(filter("body.a", "x\u001b]0;pwn\u0007y"))).toBe("body.a equals xy");
  });
});

describe("the user's filter changes", () => {
  const opened = filter("body.action", "opened");
  const closed = filter("body.action", "closed");
  const theirs = filter("body.draft", "false");

  test("a changed filter keeps its place beside one another client added", () => {
    const edits = { ...NO_WEBHOOK_EDITS, filters: [{ from: opened, to: closed }] };
    expect(editedFilters(hook(opened, theirs), edits)).toEqual([closed, theirs]);
  });

  test("a filter another client removed is not brought back by removing it, but is by changing it", () => {
    const removed = { ...NO_WEBHOOK_EDITS, filters: [{ from: opened, to: null }] };
    expect(editedFilters(hook(theirs), removed)).toEqual([theirs]);
    const changed = { ...NO_WEBHOOK_EDITS, filters: [{ from: opened, to: closed }] };
    expect(editedFilters(hook(theirs), changed)).toEqual([theirs, closed]);
  });

  test("the filter changed is the one chosen, not one that shows the same", () => {
    const looksAlike = filter("body.action", "ope\u0007ned");
    const edits = { ...NO_WEBHOOK_EDITS, filters: [{ from: opened, to: closed }] };
    expect(editedFilters(hook(looksAlike, opened), edits)).toEqual([looksAlike, closed]);
  });

  test("one added and then removed leaves the trigger's own", () => {
    const edits = {
      ...NO_WEBHOOK_EDITS,
      filters: [
        { from: null, to: closed },
        { from: closed, to: null },
      ],
    };
    expect(editedFilters(hook(opened), edits)).toEqual([opened]);
  });

  test("a save sends the changed fields alone, and an emptied key as none", () => {
    expect(webhookUpsert(hook(opened), NO_WEBHOOK_EDITS)).toEqual({ type: "webhook" });
    expect(webhookUpsert(hook(opened), { ...NO_WEBHOOK_EDITS, replayKey: "" })).toEqual({
      type: "webhook",
      dedupe: { replayKey: null },
    });
  });
});

describe("the user's grouping of requests", () => {
  const stored = {
    type: "webhook",
    dedupe: {
      replayKey: "{{headers.x-id}}",
      coalesceKey: "{{body.id}}",
      coalesceWindowSeconds: 60,
    },
  } as never;
  const grouping = (key: string, window: string) => ({
    ...NO_WEBHOOK_EDITS,
    grouping: { key, window },
  });

  test("the pair is saved together, beside the duplicate request key the task has", () => {
    expect(editedGrouping(stored, NO_WEBHOOK_EDITS)).toEqual({ key: "{{body.id}}", window: "60" });
    expect(webhookUpsert(stored, grouping("{{body.id}}", "300"))).toEqual({
      type: "webhook",
      dedupe: {
        replayKey: "{{headers.x-id}}",
        coalesceKey: "{{body.id}}",
        coalesceWindowSeconds: 300,
      },
    });
  });

  test("a changed duplicate request key alone leaves the grouping to the MC", () => {
    expect(webhookUpsert(stored, { ...NO_WEBHOOK_EDITS, replayKey: "{{body.n}}" })).toEqual({
      type: "webhook",
      dedupe: { replayKey: "{{body.n}}" },
    });
  });

  test.each([
    ["", "", true],
    ["{{body.id}}", "10", true],
    ["{{body.id}}", "3600", true],
    ["{{body.id}}", "", false],
    ["", "300", false],
    ["{{body.id}}", "9", false],
    ["{{body.id}}", "3601", false],
    ["{{body.id}}", "60.5", false],
    ["{{body.id}}", "1e2", false],
    ["{{body.id}}", "a minute", false],
  ])("key %j with window %j: may be saved %p", (key, window, fine) => {
    expect(groupingProblem(grouping(key, window)) === null).toBe(fine);
  });
});
