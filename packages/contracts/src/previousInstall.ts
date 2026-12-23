import * as Schema from "effect/Schema";

import { NonNegativeInt, ThreadId } from "./baseSchemas.ts";

/**
 * A record of an earlier install's thread that could not be read. It names the record and never
 * quotes it: what it holds is the user's. A `kept` one was imported with another time, as only its
 * own time could not be read; any other was left out.
 */
export const PreviousInstallUnreadableRecord = Schema.Struct({
  threadId: ThreadId,
  title: Schema.String,
  sequence: Schema.Int,
  type: Schema.String,
  reason: Schema.String,
  kept: Schema.Boolean,
});
export type PreviousInstallUnreadableRecord = typeof PreviousInstallUnreadableRecord.Type;

/** What could not be read of an imported thread and its subagents' threads. */
export const PreviousInstallUnreadable = Schema.Struct({
  id: ThreadId,
  leftOut: NonNegativeInt,
  kept: NonNegativeInt,
  /** The first of them; `leftOut` and `kept` count them all. */
  records: Schema.Array(PreviousInstallUnreadableRecord),
});
export type PreviousInstallUnreadable = typeof PreviousInstallUnreadable.Type;

/** The last line `POST /api/previous-installs/import` answers with. */
export const PreviousInstallImportResult = Schema.Struct({
  imported: Schema.Array(ThreadId),
  failed: Schema.Array(Schema.Struct({ id: ThreadId, message: Schema.String })),
  /** Absent when every record could be read, and from an MC older than the field. */
  unreadable: Schema.optional(Schema.Array(PreviousInstallUnreadable)),
});
export type PreviousInstallImportResult = typeof PreviousInstallImportResult.Type;
