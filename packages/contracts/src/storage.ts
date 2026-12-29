import * as Schema from "effect/Schema";

import {
  FolderPath,
  IsoDateTime,
  NonNegativeInt,
  ThreadId,
  TrimmedNonEmptyString,
} from "./baseSchemas.ts";

/**
 * What `hal-c2.threadDirectories` takes: the directories of one thread, or without
 * `threadId` every directory the machine's agents registered. Only servers with the
 * `threadDirectories` capability answer it.
 */
export const ThreadDirectoriesInput = Schema.Struct({
  threadId: Schema.optionalKey(ThreadId),
});
export type ThreadDirectoriesInput = typeof ThreadDirectoriesInput.Type;

/** A directory a thread keeps on disk. */
export const ThreadDirectory = Schema.Struct({
  path: FolderPath,
  /** `worktree` and `temporary` are the thread's own, `registered` one its agent named.
      Text, so a kind added later does not fail an older client. */
  kind: TrimmedNonEmptyString,
  threadId: ThreadId,
  /** When it was last looked through. Absent while its size is not known yet. */
  measuredAt: Schema.optionalKey(IsoDateTime),
  /** Absent with `measuredAt` there: it could not be looked through in time. */
  sizeBytes: Schema.optionalKey(NonNegativeInt),
  /** Whether the machine will delete a registered directory. Absent while not known. */
  willGo: Schema.optionalKey(Schema.Boolean),
  /** Why one that will not go stays, for people to read. */
  keptBecause: Schema.optionalKey(Schema.String),
});
export type ThreadDirectory = typeof ThreadDirectory.Type;

export const ThreadDirectoriesResult = Schema.Struct({
  directories: Schema.Array(ThreadDirectory),
  /** The sizes added up. Absent until every one is known. */
  totalBytes: Schema.optionalKey(NonNegativeInt),
  /** Sizes are on their way: ask again for them. */
  measuring: Schema.Boolean,
});
export type ThreadDirectoriesResult = typeof ThreadDirectoriesResult.Type;

/** A drive with less free than a limit one of the machine's threads set for it. */
export const LowDrive = Schema.Struct({
  mount: FolderPath,
  freeBytes: NonNegativeInt,
  totalBytes: NonNegativeInt,
  /** The highest limit it is below. */
  limitBytes: NonNegativeInt,
  /** When `freeBytes` was read. The server sends no new config as it changes. */
  readAt: IsoDateTime,
});
export type LowDrive = typeof LowDrive.Type;
