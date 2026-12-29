import * as Schema from "effect/Schema";

import {
  CommandId,
  IsoDateTime,
  ProjectId,
  ScheduledTaskId,
  ThreadId,
  TrimmedNonEmptyString,
} from "./baseSchemas.ts";
import { ModelSelection } from "./modelSelection.ts";
import {
  OrchestrationV2Actor,
  OrchestrationV2CreationSource,
  OrchestrationV2ThreadLaunchWorkspaceStrategy,
} from "./orchestrationV2.ts";
import { ProviderInteractionMode, RuntimeMode } from "./providerPolicy.ts";

/** 24-hour "HH:MM" wall-clock time. Mirrors `parseTimeOfDay` on the server. */
const TimeOfDay = TrimmedNonEmptyString.check(
  Schema.isPattern(/^([01]?\d|2[0-3]):([0-5]\d)$/),
).annotate({ description: "Local wall-clock time in 24-hour HH:MM form, such as 09:30." });

export const MIN_SCHEDULED_TASK_INTERVAL_MS = 60_000;

const ScheduledTaskIntervalMs = Schema.Int.check(Schema.isGreaterThan(0)).annotate({
  description: "Positive interval in milliseconds.",
});

const ScheduledTaskIntervalSchedule = Schema.Struct({
  type: Schema.Literal("interval").annotate({
    description: "Select interval scheduling.",
  }),
  everyMs: ScheduledTaskIntervalMs,
}).annotate({
  description: "Run repeatedly after a fixed number of milliseconds.",
});

const ScheduledTaskFixedTimeSchedule = Schema.Struct({
  type: Schema.Literal("fixed_time").annotate({
    description: "Select a fixed local wall-clock time.",
  }),
  timeOfDay: TimeOfDay,
  weekdays: Schema.optional(
    Schema.Array(
      Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 6 })).annotate({
        description: "Weekday number where 0 is Sunday and 6 is Saturday.",
      }),
    ).annotate({
      description: "Optional weekdays; omit to run every day.",
    }),
  ),
}).annotate({
  description: "Run at a fixed local wall-clock time on selected weekdays.",
});

const ISO_WITH_OFFSET =
  /^(\d{4})-(\d{2})-(\d{2})T([01]\d|2[0-3]):[0-5]\d(:[0-5]\d(\.\d+)?)?(Z|[+-]\d{2}:\d{2})$/;

const YEAR_0000 = Date.parse("0000-01-01T00:00:00Z");
const YEAR_10000 = Date.parse("+010000-01-01T00:00:00Z");

/** Date.parse rolls impossible days like Feb 30 into the next month, so check the day too. */
function isIsoWithOffset(value: string): boolean {
  const match = ISO_WITH_OFFSET.exec(value);
  // The server stores UTC, which must stay a four-digit year to decode again.
  const time = Date.parse(value);
  if (!match || !(time >= YEAR_0000 && time < YEAR_10000)) return false;
  // ISO 8601 reserves -00:00 for "offset unknown", and the MC refuses it.
  if (match[7] === "-00:00") return false;
  const [year, month, day] = [Number(match[1]), Number(match[2]), Number(match[3])];
  const leap = year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0);
  const days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1];
  return days !== undefined && day >= 1 && day <= days;
}

// Checked by filter, not pattern, to keep the MCP tool schema small.
const ScheduledTaskOnceSchedule = Schema.Struct({
  type: Schema.Literal("once").annotate({
    description: "Select a single run at one date and time.",
  }),
  runAt: TrimmedNonEmptyString.check(
    Schema.makeFilter(
      (value) => isIsoWithOffset(value) || "Expected an ISO date and time with an offset.",
    ),
  ).annotate({ description: "ISO date and time with an offset, such as 2026-11-03T09:00Z." }),
}).annotate({
  description: "Run once at a date and time, then stay without a next run.",
});

const WEBHOOK_PATH = /^(body|headers|query)(\.[^.\s]+)*$/;

// Checked by filter, not pattern, to keep the MCP tool schema small.
const WebhookPath = TrimmedNonEmptyString.check(
  Schema.makeFilter(
    (value) => WEBHOOK_PATH.test(value) || "Expected a path under body, headers or query.",
  ),
).annotate({
  description: "Where a value comes from, such as body.action or headers.x-github-event.",
});

export const ScheduledTaskWebhookFilter = Schema.Struct({
  path: WebhookPath,
  op: Schema.Literals(["equals", "notEquals", "startsWith", "in", "exists"]),
  /** A string, a list of strings for `in`, and absent for `exists`. */
  value: Schema.optional(Schema.Union([Schema.String, Schema.Array(Schema.String)])),
});
export type ScheduledTaskWebhookFilter = typeof ScheduledTaskWebhookFilter.Type;

const ScheduledTaskWebhookSignature = Schema.Struct({
  header: TrimmedNonEmptyString,
  encoding: Schema.Literals(["hex", "base64"]),
  prefix: Schema.optional(Schema.String),
});

/**
 * Runs when the task's URL receives a POST. The signature's secret is write-only: it is
 * set through `ScheduledTaskUpsertSchedule` and never read back.
 */
const ScheduledTaskWebhookSchedule = Schema.Struct({
  type: Schema.Literal("webhook").annotate({
    description: "Run when the task's webhook URL receives a request.",
  }),
  signature: Schema.optional(Schema.NullOr(ScheduledTaskWebhookSignature)),
  filters: Schema.optional(Schema.Array(ScheduledTaskWebhookFilter)),
  dedupe: Schema.optional(
    Schema.Struct({
      /** A template over the request; a delivery whose key was seen in 7 days is dropped. */
      replayKey: Schema.optional(Schema.NullOr(Schema.String)),
      /**
       * A template over the request; deliveries whose key comes out the same run once, with
       * the newest one's request, `coalesceWindowSeconds` (whole, 10 to 3600) after the first. Both
       * are set or neither; omitted keeps the stored value, null clears it.
       */
      coalesceKey: Schema.optional(Schema.NullOr(Schema.String)),
      coalesceWindowSeconds: Schema.optional(Schema.NullOr(Schema.Int)),
    }),
  ),
}).annotate({
  description: "Run when the task's webhook URL receives a request.",
});

/** A save's webhook schedule: omitted fields keep their stored values. */
const ScheduledTaskWebhookUpsertSchedule = Schema.Struct({
  ...ScheduledTaskWebhookSchedule.fields,
  signature: Schema.optional(
    Schema.NullOr(
      Schema.Struct({
        ...ScheduledTaskWebhookSignature.fields,
        /** Omitted keeps the stored secret. */
        secret: Schema.optional(TrimmedNonEmptyString),
      }),
    ),
  ),
});

/**
 * Read model for persisted schedules. Keep accepting legacy sub-minute rows so
 * users can list, disable, edit, or delete them after the write minimum changes.
 */
export const ScheduledTaskSchedule = Schema.Union([
  ScheduledTaskIntervalSchedule,
  ScheduledTaskFixedTimeSchedule,
  ScheduledTaskOnceSchedule,
  ScheduledTaskWebhookSchedule,
]).annotate({
  description: "Structured schedule. Pass an object with type 'interval', 'fixed_time' or 'once'.",
});
export type ScheduledTaskSchedule = typeof ScheduledTaskSchedule.Type;

const ScheduledTaskIntervalUpsertSchedule = Schema.Struct({
  type: Schema.Literal("interval").annotate({
    description: "Select interval scheduling.",
  }),
  everyMs: ScheduledTaskIntervalMs.check(
    Schema.isGreaterThanOrEqualTo(MIN_SCHEDULED_TASK_INTERVAL_MS),
  ).annotate({
    description: "Interval in milliseconds, with a minimum of 60000 (one minute).",
  }),
}).annotate({
  description: "Run repeatedly after a fixed number of milliseconds.",
});

/**
 * A timed schedule as a save writes it: what a Space page's cadence takes, since only a
 * scheduled task has a webhook URL.
 */
export const ScheduledTaskTimedUpsertSchedule = Schema.Union([
  ScheduledTaskIntervalUpsertSchedule,
  ScheduledTaskFixedTimeSchedule,
  ScheduledTaskOnceSchedule,
]).annotate({
  description: "Writable schedule. Pass an object with type 'interval', 'fixed_time' or 'once'.",
});
export type ScheduledTaskTimedUpsertSchedule = typeof ScheduledTaskTimedUpsertSchedule.Type;

/** Mutation model: newly created or updated interval schedules run at most once per minute. */
export const ScheduledTaskUpsertSchedule = Schema.Union([
  ScheduledTaskIntervalUpsertSchedule,
  ScheduledTaskFixedTimeSchedule,
  ScheduledTaskOnceSchedule,
  ScheduledTaskWebhookUpsertSchedule,
]).annotate({
  description: "Writable schedule. Pass an object with type 'interval', 'fixed_time' or 'once'.",
});
export type ScheduledTaskUpsertSchedule = typeof ScheduledTaskUpsertSchedule.Type;

export const ScheduledTaskRunStatus = Schema.Literals(["never", "running", "succeeded", "failed"]);
export type ScheduledTaskRunStatus = typeof ScheduledTaskRunStatus.Type;

/**
 * Where runs go. `new_thread` starts a thread each run. The one-thread modes launch their
 * thread on the first run and keep it; `fresh_session` starts each later run in a new
 * provider conversation there.
 */
export const ScheduledTaskThreadMode = Schema.Literals(["new_thread", "continue", "fresh_session"]);
export type ScheduledTaskThreadMode = typeof ScheduledTaskThreadMode.Type;

/** MCs before thread modes omit it; their bound tasks continue the conversation. */
export function scheduledTaskThreadMode(
  task: Pick<ScheduledTask, "threadId" | "threadMode">,
): ScheduledTaskThreadMode {
  return task.threadMode ?? (task.threadId === null ? "new_thread" : "continue");
}

export const ScheduledTask = Schema.Struct({
  id: ScheduledTaskId,
  title: TrimmedNonEmptyString,
  prompt: TrimmedNonEmptyString,
  enabled: Schema.Boolean,
  schedule: ScheduledTaskSchedule,
  projectId: ProjectId,
  threadId: Schema.NullOr(ThreadId),
  threadMode: Schema.optional(ScheduledTaskThreadMode),
  workspaceStrategy: OrchestrationV2ThreadLaunchWorkspaceStrategy,
  modelSelection: ModelSelection,
  runtimeMode: RuntimeMode,
  interactionMode: ProviderInteractionMode,
  createdBy: OrchestrationV2Actor,
  /** The thread whose agent made it, which may manage it from another project. */
  createdByThreadId: Schema.optional(ThreadId),
  creationSource: OrchestrationV2CreationSource,
  createdAt: IsoDateTime,
  updatedAt: IsoDateTime,
  nextRunAt: Schema.NullOr(IsoDateTime),
  lastRunAt: Schema.NullOr(IsoDateTime),
  lastRunStatus: ScheduledTaskRunStatus,
  lastRunError: Schema.NullOr(Schema.String),
  runCount: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
  /**
   * Why a task that is on could not arm, or why the MC cannot save changes to its tasks
   * (it could not read or write the saved ones); cleared once it can.
   */
  triggerError: Schema.optional(Schema.String),
  /** Which schedule this is, for `baseScheduleRevision`; an older MC sends none. */
  scheduleRevision: Schema.optional(Schema.String),
  /**
   * A `fixed_time` task's: the short name of the time zone its time is in, the MC's own, as
   * it is called at the next run ("PDT"). Absent when the MC cannot tell.
   */
  timeZone: Schema.optional(Schema.String),
  /** A webhook task's: whether its signature has a secret. Its URL is `scheduledTasks.webhookUrl`'s. */
  webhook: Schema.optional(Schema.Struct({ hasSecret: Schema.Boolean })),
});
export type ScheduledTask = typeof ScheduledTask.Type;

export const ScheduledTaskListInput = Schema.Struct({});
export type ScheduledTaskListInput = typeof ScheduledTaskListInput.Type;

export const ScheduledTaskListResult = Schema.Struct({
  tasks: Schema.Array(ScheduledTask),
});
export type ScheduledTaskListResult = typeof ScheduledTaskListResult.Type;

export const ScheduledTaskUpsertInput = Schema.Struct({
  id: Schema.optional(ScheduledTaskId),
  requireExisting: Schema.optional(Schema.Boolean).annotate({
    description: "Reject the save if the task no longer exists, for edits from a client form.",
  }),
  baseScheduleRevision: Schema.optional(Schema.String).annotate({
    description:
      "The task's scheduleRevision this edit was made on. The save is refused if the schedule changed or the task was deleted since.",
  }),
  replaceWebhook: Schema.optional(Schema.Boolean).annotate({
    description:
      "Allow a timed schedule to replace a webhook task's trigger, which drops its URL and secret. Without it the save is refused.",
  }),
  commandId: Schema.optional(CommandId),
  title: TrimmedNonEmptyString,
  prompt: TrimmedNonEmptyString,
  enabled: Schema.Boolean,
  /**
   * Omitted on an edit: keep the stored trigger, as a client with no form for it (a
   * webhook's) saves. A new task names one.
   */
  schedule: Schema.optional(ScheduledTaskUpsertSchedule),
  projectId: ProjectId,
  /**
   * With `threadMode` or `unbindThread`: omitted or null keeps the stored thread, which a
   * first run may have bound since the form opened. Without either, as older clients
   * save: omitted or null unbinds.
   */
  threadId: Schema.optional(Schema.NullOr(ThreadId)),
  /** True with no `threadId`: the user cleared the thread, so the next run starts one. */
  unbindThread: Schema.optional(Schema.Boolean),
  /** Omitted: keep the stored mode, or derive it from `threadId` for a new or rebound task. */
  threadMode: Schema.optional(ScheduledTaskThreadMode),
  workspaceStrategy: OrchestrationV2ThreadLaunchWorkspaceStrategy,
  modelSelection: ModelSelection,
  runtimeMode: RuntimeMode,
  interactionMode: ProviderInteractionMode,
  createdBy: Schema.optional(OrchestrationV2Actor),
  creationSource: Schema.optional(OrchestrationV2CreationSource),
});
export type ScheduledTaskUpsertInput = typeof ScheduledTaskUpsertInput.Type;

/** Partial update that flips only the enabled flag — never overwrites other fields. */
export const ScheduledTaskSetEnabledInput = Schema.Struct({
  id: ScheduledTaskId,
  enabled: Schema.Boolean,
});
export type ScheduledTaskSetEnabledInput = typeof ScheduledTaskSetEnabledInput.Type;

export const ScheduledTaskDeleteInput = Schema.Struct({
  id: ScheduledTaskId,
});
export type ScheduledTaskDeleteInput = typeof ScheduledTaskDeleteInput.Type;

export const ScheduledTaskRunNowInput = Schema.Struct({
  id: ScheduledTaskId,
});
export type ScheduledTaskRunNowInput = typeof ScheduledTaskRunNowInput.Type;

export const ScheduledTaskMutationResult = Schema.Struct({
  task: ScheduledTask,
});
export type ScheduledTaskMutationResult = typeof ScheduledTaskMutationResult.Type;

export const ScheduledTaskDeleteResult = Schema.Struct({
  id: ScheduledTaskId,
});
export type ScheduledTaskDeleteResult = typeof ScheduledTaskDeleteResult.Type;

export const ScheduledTaskRunNowResult = Schema.Struct({
  task: ScheduledTask,
  /** The thread the run's prompt went to; none for a run that failed to start. */
  threadId: Schema.optional(ThreadId),
});
export type ScheduledTaskRunNowResult = typeof ScheduledTaskRunNowResult.Type;

export class ScheduledTaskError extends Schema.TaggedError<ScheduledTaskError>()(
  "ScheduledTaskError",
  {
    message: Schema.String,
    taskId: Schema.optional(ScheduledTaskId),
    cause: Schema.optional(Schema.Defect()),
  },
) {}

export const ScheduledTaskWebhookInput = Schema.Struct({
  id: ScheduledTaskId,
});
export type ScheduledTaskWebhookInput = typeof ScheduledTaskWebhookInput.Type;

/**
 * A rotation of a webhook task's URL, bound to the URL path the client showed: the MC refuses
 * one the task no longer has (rotated since, or a task made again under the id).
 */
export const ScheduledTaskRotateWebhookTokenInput = Schema.Struct({
  id: ScheduledTaskId,
  path: TrimmedNonEmptyString,
});
export type ScheduledTaskRotateWebhookTokenInput = typeof ScheduledTaskRotateWebhookTokenInput.Type;

/**
 * The path of a webhook task's URL on its MC; its token authorizes runs. `url` is the full URL
 * when the task's MC says where senders reach it (`webhookBaseUrl`); without it a client puts
 * the address it connected to before the path, if that is the task's MC.
 */
export const ScheduledTaskWebhookUrlResult = Schema.Struct({
  path: TrimmedNonEmptyString,
  url: Schema.optionalKey(TrimmedNonEmptyString),
});
export type ScheduledTaskWebhookUrlResult = typeof ScheduledTaskWebhookUrlResult.Type;

/**
 * One entry of a task's run log (`scheduledTasks.listWebhookDeliveries`). `accepted` started a
 * run, whose `status` follows it and whose `trigger` says what started it (an older MC logged only
 * webhook requests, without one); the rest were skipped or turned away, `detail` saying why.
 * An `accepted` one with no `status` waits for its grouping window to close.
 */
export const ScheduledTaskWebhookDelivery = Schema.Struct({
  id: Schema.String,
  receivedAt: IsoDateTime,
  outcome: Schema.Literals([
    "accepted",
    "filtered",
    "duplicate",
    "paused",
    "rejected",
    "rateLimited",
    "busy",
  ]),
  trigger: Schema.optional(Schema.Literals(["scheduled", "manual", "webhook"])),
  detail: Schema.NullOr(Schema.String),
  /** A `duplicate` one's that joined an open grouping window: that window's entry. */
  coalescedInto: Schema.optional(Schema.String),
  /** A grouping window's: the start of the task's prompt its run was filled in from. */
  prompt: Schema.optional(Schema.String),
  status: Schema.NullOr(Schema.Literals(["running", "succeeded", "failed"])),
  error: Schema.NullOr(Schema.String),
});
export type ScheduledTaskWebhookDelivery = typeof ScheduledTaskWebhookDelivery.Type;

export const ScheduledTaskWebhookDeliveriesResult = Schema.Struct({
  deliveries: Schema.Array(ScheduledTaskWebhookDelivery),
});
export type ScheduledTaskWebhookDeliveriesResult = typeof ScheduledTaskWebhookDeliveriesResult.Type;
