import type { ScheduledTask, ScheduledTaskWebhookFilter } from "@hal-c2/contracts";

import { printable } from "../../controlCharacters.ts";

// What a webhook task's editor changes of its trigger: which requests it runs for, the key that
// drops a repeated one, and the key and window that group requests into one run. The editor
// keeps the changes, not the trigger it read, so a save leaves what another client changed
// meanwhile as it is.

/**
 * A filter as one line, as the editor shows and takes it: "body.action equals opened". A value
 * the line would lose something of (spaces around it, a quote it starts with) is in quotes.
 */
export function filterText(filter: ScheduledTaskWebhookFilter): string {
  const value =
    typeof filter.value !== "string"
      ? (filter.value ?? []).join(", ")
      : filter.value === "" || filter.value !== filter.value.trim() || filter.value.startsWith('"')
        ? JSON.stringify(filter.value)
        : filter.value;
  return printable(`${filter.path} ${filter.op}${value === "" ? "" : ` ${value}`}`);
}

const FILTER = /^(\S+)\s+(equals|notEquals|startsWith|in|exists)(?:\s+(.*))?$/;
const PATH = /^(body|headers|query)(\.[^.\s]+)*$/;

/** The value a line gives a filter: what is inside its quotes, else the text as it is. */
function valueOf(text: string): string {
  if (!text.startsWith('"')) return text;
  try {
    const quoted: unknown = JSON.parse(text);
    return typeof quoted === "string" ? quoted : text;
  } catch {
    return text;
  }
}

/** The filter a line of text names, or what is wrong with it. */
export function parseFilter(
  text: string,
): { readonly filter: ScheduledTaskWebhookFilter } | { readonly problem: string } {
  const match = FILTER.exec(text.trim());
  if (!match) {
    return {
      problem:
        'Write a filter as "body.action equals opened". The checks are equals, notEquals, startsWith, in and exists.',
    };
  }
  const [, path, op, value = ""] = match as unknown as [
    string,
    string,
    ScheduledTaskWebhookFilter["op"],
    string | undefined,
  ];
  if (!PATH.test(path)) {
    return { problem: "A filter reads body, headers or query, such as body.action." };
  }
  if (op === "exists") {
    return value === ""
      ? { filter: { path, op } }
      : { problem: "An exists filter takes no value, such as body.action exists." };
  }
  if (op === "in") {
    const values = value
      .split(",")
      .map((one) => one.trim())
      .filter((one) => one !== "");
    return values.length > 0
      ? { filter: { path, op, value: values } }
      : { problem: "An in filter needs its values, such as body.action in opened, reopened." };
  }
  return value === ""
    ? { problem: `The filter needs a value, such as ${path} ${op} opened.` }
    : { filter: { path, op, value: valueOf(value) } };
}

/** One change to the filters: added (no `from`), changed, or removed (no `to`). */
export interface FilterEdit {
  readonly from: ScheduledTaskWebhookFilter | null;
  readonly to: ScheduledTaskWebhookFilter | null;
}

/**
 * What groups requests into one run, as typed: requests with the same `key` within `window`
 * seconds of the first run the task once. Neither works without the other.
 */
export interface Grouping {
  readonly key: string;
  readonly window: string;
}

/** The user's changes to a webhook trigger. */
export interface WebhookEdits {
  readonly filters: ReadonlyArray<FilterEdit>;
  /** The key typed; "" clears it, null leaves the task's own. */
  readonly replayKey: string | null;
  /** The pair as the user left it; an empty key clears both, null leaves the task's own. */
  readonly grouping: Grouping | null;
}

export const NO_WEBHOOK_EDITS: WebhookEdits = { filters: [], replayKey: null, grouping: null };

type Schedule = ScheduledTask["schedule"] | null | undefined;

/** By what they hold: two different filters can show the same text. */
const sameFilter = (a: ScheduledTaskWebhookFilter, b: ScheduledTaskWebhookFilter): boolean =>
  a.path === b.path &&
  a.op === b.op &&
  JSON.stringify(a.value ?? null) === JSON.stringify(b.value ?? null);

/** The trigger's filters with the user's changes made to them. */
export function editedFilters(
  schedule: Schedule,
  edits: WebhookEdits,
): ReadonlyArray<ScheduledTaskWebhookFilter> {
  const filters = schedule?.type === "webhook" ? [...(schedule.filters ?? [])] : [];
  for (const { from, to } of edits.filters) {
    const at = from === null ? -1 : filters.findIndex((one) => sameFilter(one, from));
    if (at >= 0) filters.splice(at, 1, ...(to === null ? [] : [to]));
    // One removed elsewhere meanwhile: what the user wrote in its place still counts.
    else if (to !== null) filters.push(to);
  }
  return filters;
}

/** The key that drops a repeated request, with the user's change. */
export const editedReplayKey = (schedule: Schedule, edits: WebhookEdits): string =>
  edits.replayKey ?? (schedule?.type === "webhook" ? (schedule.dedupe?.replayKey ?? "") : "");

/** What groups the task's requests, with the user's change; an empty key groups none. */
export function editedGrouping(schedule: Schedule, edits: WebhookEdits): Grouping {
  if (edits.grouping !== null) return edits.grouping;
  const dedupe = schedule?.type === "webhook" ? schedule.dedupe : undefined;
  return {
    key: dedupe?.coalesceKey ?? "",
    window: dedupe?.coalesceWindowSeconds == null ? "" : String(dedupe.coalesceWindowSeconds),
  };
}

const MIN_WINDOW_SECONDS = 10;
const MAX_WINDOW_SECONDS = 3600;

/** What is wrong with the grouping the user typed, or null: the MC refuses the same. */
export function groupingProblem(edits: WebhookEdits): string | null {
  if (edits.grouping === null) return null;
  const { key, window } = edits.grouping;
  if (key === "" && window === "") return null;
  if (key === "")
    return "A grouping window needs the key that says which requests belong together.";
  if (window === "")
    return "Requests are grouped for a time: give the window in seconds, such as 300.";
  const seconds = /^\d+$/.test(window) ? Number(window) : Number.NaN;
  return seconds >= MIN_WINDOW_SECONDS && seconds <= MAX_WINDOW_SECONDS
    ? null
    : `The grouping window is a whole number of seconds, ${MIN_WINDOW_SECONDS} to ${MAX_WINDOW_SECONDS}.`;
}

/**
 * The keys to save. The MC keeps a grouping left out but not a duplicate request key, so a
 * save of the grouping names both.
 */
function dedupeUpsert(schedule: Schedule, edits: WebhookEdits): Record<string, unknown> {
  if (edits.replayKey === null && edits.grouping === null) return {};
  const { grouping } = edits;
  return {
    dedupe: {
      replayKey: editedReplayKey(schedule, edits) || null,
      ...(grouping === null
        ? {}
        : {
            coalesceKey: grouping.key || null,
            coalesceWindowSeconds: grouping.key === "" ? null : Number(grouping.window),
          }),
    },
  };
}

/**
 * The trigger to save for a webhook task: only the fields the user changed, on top of the
 * trigger the task has now. The MC keeps the ones left out (the signature among them).
 */
export function webhookUpsert(schedule: Schedule, edits: WebhookEdits): Record<string, unknown> {
  return {
    type: "webhook",
    ...(edits.filters.length === 0 ? {} : { filters: editedFilters(schedule, edits) }),
    ...dedupeUpsert(schedule, edits),
  };
}

export const webhookEdited = (edits: WebhookEdits): boolean =>
  edits.filters.length > 0 || edits.replayKey !== null || edits.grouping !== null;
