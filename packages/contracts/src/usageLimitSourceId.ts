import * as Schema from "effect/Schema";

/**
 * Id of one usage limit source a plugin reports, stable across reads so a
 * source keeps its rows in Limits. Lives in its own module so the contracts
 * that name a source can import it without importing each other.
 */
export const UsageLimitSourceId = Schema.String.pipe(Schema.brand("UsageLimitSourceId"));
export type UsageLimitSourceId = typeof UsageLimitSourceId.Type;
