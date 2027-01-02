import * as Effect from "effect/Effect";
import * as Schema from "effect/Schema";
import * as SchemaTransformation from "effect/SchemaTransformation";

import { TrimmedNonEmptyString } from "./baseSchemas.ts";

export const MAX_THREAD_TAG_LENGTH = 64;

/** A tag as `thread.tag.set` takes it. Tags match by exact spelling and case once trimmed. */
export const ThreadTag = TrimmedNonEmptyString.check(
  Schema.isMaxLength(MAX_THREAD_TAG_LENGTH),
  Schema.isPattern(/^[^\p{Cc}\p{Zl}\p{Zp}]*$/u),
);
export type ThreadTag = typeof ThreadTag.Type;

/** The tags in a list from storage, another MC or a hand edit: what is no tag goes alone. */
export function readThreadTags(stored: unknown): ReadonlyArray<string> {
  if (!Array.isArray(stored)) return [];
  const tags = stored.flatMap((tag) => (typeof tag === "string" ? [tag.trim()] : []));
  return [...new Set(tags.filter((tag) => tag !== ""))];
}

/** Tags as threads and settings hold them: never a decode failure ({@link readThreadTags}). */
export const StoredThreadTags = Schema.Unknown.pipe(
  Schema.decodeTo(
    Schema.Array(Schema.String),
    SchemaTransformation.transform<ReadonlyArray<string>, unknown>({
      decode: readThreadTags,
      encode: (tags) => tags,
    }),
  ),
);

/** `StoredThreadTags` for a settings document, where a missing list is an empty one. */
export const HiddenThreadTags = StoredThreadTags.pipe(
  Schema.withDecodingDefault(Effect.succeed([])),
);
