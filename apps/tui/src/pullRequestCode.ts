// A pull request's changes, which the MC serves over HTTP rather than the socket, a slice of
// whole files at a time (`POST /api/pull-requests/diff`).
import type { PullRequestDiffInput, PullRequestDiffResult } from "@hal-c2/contracts";
import {
  makeEnvironmentHttpApiGroupClient,
  remoteHttpClientLayer,
} from "@hal-c2/client-runtime/rpc";
import * as Effect from "effect/Effect";

import type { ReviewDiff } from "./featureClient.ts";

/** Past this many characters no further slice is asked for: the viewer lays out every file. */
const PATCH_CAP = 400_000;

/** One slice, asked of the MC at `httpBaseUrl`. */
export const fetchPullRequestDiff = (
  mc: {
    readonly httpBaseUrl: string;
    readonly bearerToken: string | null;
    readonly fetch?: typeof globalThis.fetch;
  },
  input: PullRequestDiffInput,
): Promise<PullRequestDiffResult> =>
  Effect.runPromise(
    makeEnvironmentHttpApiGroupClient(mc.httpBaseUrl, "pullRequests").pipe(
      Effect.flatMap((client) =>
        client.diff({
          headers: mc.bearerToken ? { authorization: `Bearer ${mc.bearerToken}` } : {},
          payload: input,
        }),
      ),
      Effect.provide(remoteHttpClientLayer(mc.fetch ?? globalThis.fetch)),
    ),
  );

/**
 * Every slice `read` gives, joined for the viewer, with the host's own counts for the files
 * whose lines it withheld. A slice that is the diff's first again (the pull request changed
 * meanwhile) drops what was gathered before it.
 */
export async function readPullRequestDiff(
  read: (cursor: string | undefined) => Promise<PullRequestDiffResult>,
): Promise<ReviewDiff> {
  let slices: PullRequestDiffResult[] = [];
  let size = 0;
  let restarts = 0;
  let cursor: string | undefined;
  do {
    const slice = await read(cursor);
    if (slice.restarted === true) {
      restarts += 1;
      if (restarts > 3) throw new Error("It keeps changing while it is read. Try again.");
      slices = [];
      size = 0;
    }
    slices.push(slice);
    size += slice.patch.length;
    cursor = slice.nextCursor ?? undefined;
  } while (cursor !== undefined && size < PATCH_CAP);
  const notice = [
    slices.some((slice) => slice.truncated)
      ? "The host left out the lines of some files (binary, or too large)."
      : "",
    cursor === undefined ? "" : "Too large to show whole: more files follow on the host.",
  ]
    .filter(Boolean)
    .join(" ");
  return {
    diff: slices.map((slice) => slice.patch).join(""),
    truncated: notice !== "",
    files: slices
      .flatMap((slice) => slice.omittedFileStats ?? [])
      .map((file) => ({ ...file, previousPath: null })),
    notice,
  };
}
