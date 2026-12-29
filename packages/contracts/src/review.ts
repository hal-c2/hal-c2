import * as Schema from "effect/Schema";
import { ExactPath, FolderPath, TrimmedNonEmptyString } from "./baseSchemas.ts";
import { GitCommandError } from "./git.ts";
import { VcsError } from "./vcs.ts";

export const ReviewDiffPreviewInput = Schema.Struct({
  cwd: FolderPath,
  baseRef: Schema.optional(TrimmedNonEmptyString),
  ignoreWhitespace: Schema.optionalKey(Schema.Boolean),
  /** Leave untracked files out, so tracked changes show before a slow listing ends. */
  trackedOnly: Schema.optionalKey(Schema.Boolean),
  file: Schema.optionalKey(
    Schema.Struct({
      path: Schema.NonEmptyString,
      previousPath: Schema.NullOr(Schema.NonEmptyString),
      sourceKind: Schema.Literals(["working-tree", "branch-range"]),
    }),
  ),
});
export type ReviewDiffPreviewInput = typeof ReviewDiffPreviewInput.Type;

export const ReviewDiffPreviewSourceKind = Schema.Literals(["working-tree", "branch-range"]);
export type ReviewDiffPreviewSourceKind = typeof ReviewDiffPreviewSourceKind.Type;

export const ReviewDiffChangeType = Schema.Literals([
  "change",
  "rename-pure",
  "rename-changed",
  "new",
  "deleted",
]);
export type ReviewDiffChangeType = typeof ReviewDiffChangeType.Type;

export const ReviewDiffFileStat = Schema.Struct({
  path: Schema.String,
  previousPath: Schema.NullOr(Schema.String),
  /** Known before the file's patch is loaded. Absent on older servers. */
  changeType: Schema.optionalKey(ReviewDiffChangeType),
  additions: Schema.Number,
  deletions: Schema.Number,
});
export type ReviewDiffFileStat = typeof ReviewDiffFileStat.Type;

export const ReviewDiffPreviewSource = Schema.Struct({
  id: TrimmedNonEmptyString,
  kind: ReviewDiffPreviewSourceKind,
  title: TrimmedNonEmptyString,
  baseRef: Schema.NullOr(TrimmedNonEmptyString),
  headRef: Schema.NullOr(TrimmedNonEmptyString),
  diff: Schema.String,
  diffHash: TrimmedNonEmptyString,
  truncated: Schema.Boolean,
  /**
   * Complete statistics, independent of patch limits. Absent on older servers, and when
   * untracked files were left out (`truncated` is then set): they could not be listed,
   * or are too large to read.
   */
  files: Schema.optionalKey(Schema.Array(ReviewDiffFileStat)),
  /**
   * `true` when the untracked files were too many to list, so `files` is absent: a client
   * says that in place of the change totals. Absent otherwise, and on older servers.
   */
  tooManyUntracked: Schema.optionalKey(Schema.Boolean),
});
export type ReviewDiffPreviewSource = typeof ReviewDiffPreviewSource.Type;

export const ReviewDiffFileContentsInput = Schema.Struct({
  cwd: FolderPath,
  /**
   * `commit`, for a file of `review.getCommitDiff`, only to servers with `commitDiffs`:
   * `headRef` is the commit, and `baseRef` is not read.
   */
  sourceKind: Schema.Literals([...ReviewDiffPreviewSourceKind.literals, "commit"]),
  changeType: ReviewDiffChangeType,
  baseRef: Schema.NullOr(TrimmedNonEmptyString),
  headRef: Schema.NullOr(TrimmedNonEmptyString),
  oldPath: ExactPath,
  newPath: ExactPath,
});
export type ReviewDiffFileContentsInput = typeof ReviewDiffFileContentsInput.Type;

export const ReviewDiffFileContentsResult = Schema.Struct({
  oldContents: Schema.String,
  newContents: Schema.String,
});
export type ReviewDiffFileContentsResult = typeof ReviewDiffFileContentsResult.Type;

export const ReviewDiffPreviewResult = Schema.Struct({
  cwd: FolderPath,
  generatedAt: Schema.DateTimeUtc,
  sources: Schema.Array(ReviewDiffPreviewSource),
});
export type ReviewDiffPreviewResult = typeof ReviewDiffPreviewResult.Type;

export const ReviewDiffPreviewError = Schema.Union([VcsError, GitCommandError]);
export type ReviewDiffPreviewError = typeof ReviewDiffPreviewError.Type;

/** A commit to show in a list or a diff's header. */
export const ReviewCommit = Schema.Struct({
  /** The whole hash. */
  sha: TrimmedNonEmptyString,
  /** The message's first line, without control characters, 300 characters at most. */
  subject: Schema.String,
  /** Cleaned as `subject`, 100 characters at most. */
  authorName: Schema.String,
  /** ISO 8601, in the committer's time zone. */
  committedAt: Schema.String,
});
export type ReviewCommit = typeof ReviewCommit.Type;

export const ReviewBranchCommitsInput = Schema.Struct({
  cwd: FolderPath,
  /** The base the user picked. Without it, the one `review.getDiffPreview` compares with. */
  baseRef: Schema.optional(TrimmedNonEmptyString),
});
export type ReviewBranchCommitsInput = typeof ReviewBranchCommitsInput.Type;

export const ReviewBranchCommitsResult = Schema.Struct({
  /** The commits the branch has over `baseRef`, newest first, 100 at most. */
  commits: Schema.Array(ReviewCommit),
  /** `true` when there are more than `commits`. */
  truncated: Schema.Boolean,
  /** Null when the branch has no base, and so no commits of its own to tell. */
  baseRef: Schema.NullOr(TrimmedNonEmptyString),
});
export type ReviewBranchCommitsResult = typeof ReviewBranchCommitsResult.Type;

export const ReviewCommitDiffInput = Schema.Struct({
  cwd: FolderPath,
  /** The commit's hash, or its first characters, four at least. Never a branch or tag. */
  sha: TrimmedNonEmptyString,
  ignoreWhitespace: Schema.optionalKey(Schema.Boolean),
  /** One file's changes alone, with room for a larger patch. */
  file: Schema.optionalKey(
    Schema.Struct({
      path: Schema.NonEmptyString,
      previousPath: Schema.NullOr(Schema.NonEmptyString),
    }),
  ),
});
export type ReviewCommitDiffInput = typeof ReviewCommitDiffInput.Type;

export const ReviewCommitDiffResult = Schema.Struct({
  cwd: FolderPath,
  generatedAt: Schema.DateTimeUtc,
  commit: ReviewCommit,
  /**
   * What the commit changed, as a source of `review.getDiffPreview` of a kind of its own.
   * `headRef` is the commit and `baseRef` its first parent, null for a first commit.
   */
  source: Schema.Struct({
    ...ReviewDiffPreviewSource.fields,
    kind: Schema.Literal("commit"),
  }),
});
export type ReviewCommitDiffResult = typeof ReviewCommitDiffResult.Type;

/**
 * `commit-not-found`: the checkout does not have it. `ambiguous-hash`: more than one commit
 * starts so. `parent-missing`: a shallow clone ends at it, so its changes are not known.
 */
export const ReviewCommitUnavailableReason = Schema.Literals([
  "commit-not-found",
  "ambiguous-hash",
  "parent-missing",
]);
export type ReviewCommitUnavailableReason = typeof ReviewCommitUnavailableReason.Type;

export class ReviewCommitUnavailableError extends Schema.TaggedError<ReviewCommitUnavailableError>()(
  "ReviewCommitUnavailableError",
  {
    operation: Schema.String,
    cwd: Schema.String,
    reason: ReviewCommitUnavailableReason,
    detail: Schema.String,
  },
) {
  override get message(): string {
    return this.detail;
  }
}

export const ReviewCommitError = Schema.Union([
  ReviewCommitUnavailableError,
  ...ReviewDiffPreviewError.members,
]);
export type ReviewCommitError = typeof ReviewCommitError.Type;

export const ReviewCommitLinkInput = Schema.Struct({
  cwd: FolderPath,
  /** Any web address. It is taken apart and never fetched. */
  url: Schema.String,
});
export type ReviewCommitLinkInput = typeof ReviewCommitLinkInput.Type;

export const ReviewCommitLinkResult = Schema.Struct({
  /** Null when `url` is no commit's, or of a repository no remote of the checkout names. */
  link: Schema.NullOr(
    Schema.Struct({
      /** As the address has it, perhaps short. The checkout may not have the commit. */
      sha: TrimmedNonEmptyString,
      /** The checkout's remote for the repository. */
      remote: TrimmedNonEmptyString,
      /** `host/owner/name`, lowercase. */
      repository: TrimmedNonEmptyString,
      /** The pull request the address shows the commit in: open it in that one's review. */
      pullRequestNumber: Schema.optionalKey(Schema.Number),
    }),
  ),
});
export type ReviewCommitLinkResult = typeof ReviewCommitLinkResult.Type;
