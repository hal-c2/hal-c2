// The requests the feature areas (src/host/features) make, next to the
// client's core in connection.ts. Each is one RPC from packages/contracts.
import {
  ExactPath,
  FolderPath,
  TrimmedNonEmptyString,
  WS_METHODS,
  type PreviewSessionSnapshot,
  type ProjectId,
  type ProjectScript,
  type ProviderInstanceMutation,
  type ServerProvider,
  type ServerProviderUpdateInput,
  type ServerSettings,
  type ServerSettingsPatch,
  type GitPreparePullRequestThreadResult,
  type GitResolvePullRequestResult,
  type PullRequestActionInput,
  type PullRequestActivity,
  type PullRequestLabelCandidateList,
  type PullRequestLabelChangeInput,
  type PullRequestReviewerCandidateList,
  type PullRequestReviewerCandidatesInput,
  type PullRequestReviewerRequestInput,
  type PullRequestDetail,
  type PullRequestDiffInput,
  type PullRequestLinkedThreadsResult,
  type PullRequestListState,
  type PullRequestListEntry,
  type PullRequestListProjectError,
  type PullRequestProviderSummary,
  type PullRequestRef,
  type PullRequestThreadReplyInput,
  type PullRequestThreadResolutionInput,
  type ReviewBranchCommitsResult,
  type ReviewCommit,
  type ReviewCommitLinkResult,
  type ReviewDiffFileStat,
  type ReviewDiffPreviewSource,
  type SourceControlPublishRepositoryInput,
  type SourceControlPublishRepositoryResult,
  type ThreadId,
  type ThreadPullRequestLink,
  type VcsCreateWorktreeResult,
  type VcsStatusResult,
} from "@hal-c2/contracts";
import {
  deleteProject,
  linkThreadPullRequest,
  unlinkThreadPullRequest,
  updateProject,
  watchThreadPullRequest,
} from "@hal-c2/client-runtime/operations";
import { EnvironmentSupervisor } from "@hal-c2/client-runtime/connection";
import { request } from "@hal-c2/client-runtime/rpc";
import * as Effect from "effect/Effect";
import * as Option from "effect/Option";
import * as SubscriptionRef from "effect/SubscriptionRef";

import type { TuiRuntime } from "./connection.ts";
import { fetchPullRequestDiff, readPullRequestDiff } from "./pullRequestCode.ts";

export type PullRequestLinkTarget = Pick<
  ThreadPullRequestLink,
  "host" | "repository" | "number" | "url"
>;

/** The kinds of news that wake a thread; `notifyPassing` adds checks that pass, not only fail. */
export interface PullRequestNews {
  readonly notify: NonNullable<ThreadPullRequestLink["notify"]>;
  readonly notifyPassing: boolean;
}

/** A listing as the terminal needs it: rows, projects the MC could not read, and hosts it cannot reach. */
export interface PullRequestListing {
  readonly entries: ReadonlyArray<PullRequestListEntry>;
  readonly errors: ReadonlyArray<PullRequestListProjectError>;
  /** Only the providers that are not configured; `detail` says which credential is missing. */
  readonly providers: ReadonlyArray<PullRequestProviderSummary>;
}

/** A pull request's changes, or one commit of them. */
export type PullRequestDiffRef = Omit<PullRequestDiffInput, "cursor">;

export interface TuiFeatureClient {
  /** Write a workspace file (`projects.writeFile`). */
  readonly writeFile: (cwd: string, relativePath: string, contents: string) => Promise<void>;
  /** Probe every provider again, models included (`server.refreshProviders`). */
  readonly refreshProviders: () => Promise<ReadonlyArray<ServerProvider>>;
  /** Run a provider's own updater (`server.updateProvider`); resolves when it finished. */
  readonly updateProvider: (
    input: ServerProviderUpdateInput,
  ) => Promise<ReadonlyArray<ServerProvider>>;
  /** Change server settings, optionally one provider instance with them (`server.updateSettings`). */
  readonly updateSettings: (
    patch: ServerSettingsPatch,
    providerInstanceMutation?: ProviderInstanceMutation,
  ) => Promise<ServerSettings>;
  /** Change a project's name, trust, pin, archive, workspace default or scripts (`project.update`). */
  readonly updateProject: (
    projectId: ProjectId,
    change: {
      readonly title?: string;
      readonly scripts?: ReadonlyArray<ProjectScript>;
      /** Where the project's new threads start; null follows the environment. */
      readonly defaultThreadEnvMode?: "local" | "worktree" | null;
      readonly trusted?: boolean;
      readonly pinned?: boolean;
      readonly archived?: boolean;
    },
  ) => Promise<void>;
  /** Forget a project and its threads; its folder is not touched (`project.delete`). */
  readonly deleteProject: (projectId: ProjectId) => Promise<void>;
  /** The thread's open previews (`preview.list`). */
  readonly listPreviews: (threadId: ThreadId) => Promise<ReadonlyArray<PreviewSessionSnapshot>>;
  readonly openPreview: (threadId: ThreadId, url: string) => Promise<PreviewSessionSnapshot>;
  readonly refreshPreview: (threadId: ThreadId, tabId: string) => Promise<void>;
  readonly closePreview: (threadId: ThreadId, tabId: string) => Promise<void>;
  /** Read the status of a checkout of that project again now (`vcs.refreshStatus`). */
  readonly refreshVcsStatus: (cwd: string, projectId?: ProjectId) => Promise<VcsStatusResult>;
  /** Create a branch and, by default, switch the checkout to it (`vcs.createRef`). */
  readonly createRef: (cwd: string, refName: string) => Promise<string>;
  /**
   * A new worktree on a new branch off `baseRef`; the server picks its path (`vcs.createWorktree`).
   * In a cluster `projectId` says whose checkout `cwd` is, here and in `removeWorktree`.
   */
  readonly createWorktree: (
    cwd: string,
    baseRef: string,
    newRef: string,
    projectId?: string,
  ) => Promise<VcsCreateWorktreeResult["worktree"]>;
  /** Remove a worktree's folder; its branch stays (`vcs.removeWorktree`). */
  readonly removeWorktree: (cwd: string, path: string, projectId?: string) => Promise<void>;
  readonly initRepository: (cwd: string) => Promise<void>;
  /**
   * A pull request from a URL, a `gh pr checkout` line or `#number` (`git.resolvePullRequest`).
   * `projectId` says whose machine `cwd` is on: two can have the same path.
   */
  readonly resolvePullRequest: (
    cwd: string,
    reference: string,
    projectId: string | null,
  ) => Promise<GitResolvePullRequestResult["pullRequest"]>;
  /** Check the pull request out here or in a worktree (`git.preparePullRequestThread`). */
  readonly preparePullRequest: (
    input: {
      readonly cwd: string;
      readonly reference: string;
      readonly mode: "local" | "worktree";
      readonly threadId?: ThreadId;
    },
    projectId: string | null,
  ) => Promise<GitPreparePullRequestThreadResult>;
  /**
   * The project's pull requests (`pullRequests.list`), the open ones unless told otherwise, with
   * what the MC could not read. `query` has the hosts that can search text find more; one that
   * can't answers unnarrowed, so its rows are left out.
   */
  readonly listPullRequests: (
    projectId: ProjectId,
    options?: { readonly state?: PullRequestListState; readonly query?: string },
  ) => Promise<PullRequestListing>;
  /** The threads working on a pull request (`pullRequests.linkedThreads`). */
  readonly linkedThreads: (ref: PullRequestRef) => Promise<PullRequestLinkedThreadsResult>;
  /** Links the pull request to the thread, whose news then wakes it (`thread.pull-request.link`). */
  readonly linkPullRequest: (threadId: ThreadId, link: PullRequestLinkTarget) => Promise<void>;
  readonly unlinkPullRequest: (threadId: ThreadId, link: PullRequestLinkTarget) => Promise<void>;
  /** Chooses the news of a linked one that wakes the thread (`thread.pull-request-link.notify`). */
  readonly watchPullRequest: (
    threadId: ThreadId,
    link: PullRequestLinkTarget,
    /** All of it, none of it, or what the user chose. */
    news: boolean | PullRequestNews,
  ) => Promise<void>;
  /** One pull request with what its host and this viewer allow (`pullRequests.detail`). */
  readonly pullRequestDetail: (ref: PullRequestRef) => Promise<PullRequestDetail>;
  /** Its changes, every file with its line counts (`POST /api/pull-requests/diff`). */
  readonly pullRequestDiff: (ref: PullRequestDiffRef) => Promise<ReviewDiff>;
  /** Its conversation, the review threads in it (`pullRequests.activity`). */
  readonly pullRequestActivity: (ref: PullRequestRef) => Promise<PullRequestActivity>;
  /** Answer a review thread (`pullRequests.replyToThread`). */
  readonly replyToThread: (input: PullRequestThreadReplyInput) => Promise<void>;
  /** Mark a review thread resolved, or open again (`pullRequests.setThreadResolution`). */
  readonly setThreadResolution: (input: PullRequestThreadResolutionInput) => Promise<void>;
  /** Merge, close, mark ready, allow maintainer edits… (`pullRequests.runAction`). */
  readonly runPullRequestAction: (input: PullRequestActionInput) => Promise<void>;
  /**
   * Who may be asked to review, and who already was (`pullRequests.reviewerCandidates`): the
   * host's first page, or everyone a `query` names by login or name.
   */
  readonly reviewerCandidates: (
    input: PullRequestReviewerCandidatesInput,
  ) => Promise<PullRequestReviewerCandidateList>;
  /** Ask for a review, or take the request back (`pullRequests.requestReviewers`). */
  readonly requestReviewers: (input: PullRequestReviewerRequestInput) => Promise<void>;
  /** The repository's labels and which this pull request wears (`pullRequests.labelCandidates`). */
  readonly labelCandidates: (ref: PullRequestRef) => Promise<PullRequestLabelCandidateList>;
  /** Put labels on, or take them off (`pullRequests.setLabels`). */
  readonly setLabels: (input: PullRequestLabelChangeInput) => Promise<void>;
  /**
   * Create the repository on a provider and make it the remote (`sourceControl.publishRepository`).
   * `projectId` says whose machine `cwd` is on: two can have the same path.
   */
  readonly publishRepository: (
    input: SourceControlPublishRepositoryInput,
    projectId: string | null,
  ) => Promise<SourceControlPublishRepositoryResult>;
  /**
   * The checkout's changes since `baseRef` as one unified diff, whitespace-only
   * changes left out on request (`review.getDiffPreview`, its branch-range source).
   * A null `baseRef` asks for the uncommitted changes instead, untracked files
   * included (its working-tree source).
   */
  readonly reviewDiff: (
    cwd: string,
    baseRef: string | null,
    ignoreWhitespace: boolean,
  ) => Promise<ReviewDiff>;
  /*
   * One commit at a time, only from an MC with the capability `commitDiffs`. `projectId` says
   * whose machine `cwd` is on: two can have the same path.
   */
  /** The commits the checkout's branch has over its base (`review.getBranchCommits`). */
  readonly branchCommits: (
    cwd: string,
    projectId: string | null,
  ) => Promise<ReviewBranchCommitsResult>;
  /** What one commit changed (`review.getCommitDiff`); rejects with what the MC says is amiss. */
  readonly commitDiff: (
    cwd: string,
    sha: string,
    ignoreWhitespace: boolean,
    projectId: string | null,
  ) => Promise<{ readonly commit: ReviewCommit; readonly diff: ReviewDiff }>;
  /** The commit of the checkout's repository `url` is the address of (`review.getCommitLink`). */
  readonly commitLink: (
    cwd: string,
    url: string,
    projectId: string | null,
  ) => Promise<ReviewCommitLinkResult["link"]>;
}

const text = (value: string) => TrimmedNonEmptyString.make(value);

/** A checkout's changes as the MC previews them. */
export interface ReviewDiff extends Pick<ReviewDiffPreviewSource, "diff" | "truncated"> {
  /**
   * Every changed file, those a cut `diff` does not reach too. Null when the MC does not know:
   * it then left untracked files out, too large or too many to read.
   */
  readonly files: ReadonlyArray<ReviewDiffFileStat> | null;
  /** What to say is missing, where the MC's own words for its previews do not fit. */
  readonly notice?: string;
}

/**
 * The diff `reviewDiff` asked for from the MC's preview: its commits since the base
 * (`branch-range`), or with no base its uncommitted changes (`working-tree`).
 */
export const reviewSourceDiff = (
  sources: ReadonlyArray<Pick<ReviewDiffPreviewSource, "kind" | "diff" | "truncated" | "files">>,
  baseRef: string | null,
): ReviewDiff => {
  const kind = baseRef === null ? "working-tree" : "branch-range";
  const source = sources.find((candidate) => candidate.kind === kind);
  if (!source) return { diff: "", truncated: false, files: [] };
  return { diff: source.diff, truncated: source.truncated, files: source.files ?? null };
};

export function makeFeatureClient(runtime: TuiRuntime): TuiFeatureClient {
  return {
    writeFile: (cwd, relativePath, contents) =>
      runtime.runPromise(
        request(WS_METHODS.projectsWriteFile, {
          cwd: FolderPath.make(cwd),
          relativePath: ExactPath.make(relativePath),
          contents,
        }).pipe(Effect.asVoid),
      ),
    refreshProviders: () =>
      runtime.runPromise(
        request(WS_METHODS.serverRefreshProviders, { refreshModels: true }).pipe(
          Effect.map((result) => result.providers),
        ),
      ),
    updateProvider: (input) =>
      runtime.runPromise(
        request(WS_METHODS.serverUpdateProvider, input).pipe(
          Effect.map((result) => result.providers),
        ),
      ),
    updateSettings: (patch, providerInstanceMutation) =>
      runtime.runPromise(
        request(WS_METHODS.serverUpdateSettings, {
          patch,
          ...(providerInstanceMutation ? { providerInstanceMutation } : {}),
        }),
      ),
    updateProject: (projectId, change) =>
      runtime.runPromise(updateProject({ projectId, ...change }).pipe(Effect.asVoid)),
    deleteProject: (projectId) =>
      // The MC only removes a project that still has threads when told to take them along.
      runtime.runPromise(deleteProject({ projectId, force: true }).pipe(Effect.asVoid)),
    listPreviews: (threadId) =>
      runtime.runPromise(
        request(WS_METHODS.previewList, { threadId }).pipe(Effect.map((result) => result.sessions)),
      ),
    openPreview: (threadId, url) =>
      runtime.runPromise(request(WS_METHODS.previewOpen, { threadId, url: url as never })),
    refreshPreview: (threadId, tabId) =>
      runtime.runPromise(
        request(WS_METHODS.previewRefresh, { threadId, tabId: tabId as never }).pipe(Effect.asVoid),
      ),
    closePreview: (threadId, tabId) =>
      runtime.runPromise(
        request(WS_METHODS.previewClose, { threadId, tabId: tabId as never }).pipe(Effect.asVoid),
      ),
    refreshVcsStatus: (cwd) =>
      runtime.runPromise(request(WS_METHODS.vcsRefreshStatus, { cwd: FolderPath.make(cwd) })),
    createRef: (cwd, refName) =>
      runtime.runPromise(
        request(WS_METHODS.vcsCreateRef, {
          cwd: FolderPath.make(cwd),
          refName: text(refName),
          switchRef: true,
        }).pipe(Effect.map((result) => result.refName as string)),
      ),
    createWorktree: (cwd, baseRef, newRef) =>
      runtime.runPromise(
        request(WS_METHODS.vcsCreateWorktree, {
          cwd: FolderPath.make(cwd),
          refName: text(baseRef),
          newRefName: text(newRef),
          path: null,
        }).pipe(Effect.map((result) => result.worktree)),
      ),
    removeWorktree: (cwd, path) =>
      runtime.runPromise(
        request(WS_METHODS.vcsRemoveWorktree, {
          cwd: FolderPath.make(cwd),
          path: FolderPath.make(path),
        }).pipe(Effect.asVoid),
      ),
    initRepository: (cwd) =>
      runtime.runPromise(
        request(WS_METHODS.vcsInit, { cwd: FolderPath.make(cwd) }).pipe(Effect.asVoid),
      ),
    resolvePullRequest: (cwd, reference) =>
      runtime.runPromise(
        request(WS_METHODS.gitResolvePullRequest, {
          cwd: FolderPath.make(cwd),
          reference: text(reference),
        }).pipe(Effect.map((result) => result.pullRequest)),
      ),
    preparePullRequest: (input) =>
      runtime.runPromise(
        request(WS_METHODS.gitPreparePullRequestThread, {
          cwd: FolderPath.make(input.cwd),
          reference: text(input.reference),
          mode: input.mode,
          ...(input.threadId ? { threadId: input.threadId } : {}),
        }),
      ),
    listPullRequests: (projectId, { state = "open", query } = {}) =>
      runtime.runPromise(
        request(WS_METHODS.pullRequestsList, {
          state,
          projectId,
          ...(query ? { query: text(query.slice(0, 200).trim()) } : {}),
        }).pipe(
          Effect.map(({ entries, errors, providers }) => {
            const unsearched = new Set(
              providers.filter((each) => !each.searchesOnHost).map((each) => each.host),
            );
            return {
              entries: query ? entries.filter((entry) => !unsearched.has(entry.host)) : entries,
              errors,
              providers: providers.filter((provider) => !provider.configured),
            };
          }),
        ),
      ),
    linkedThreads: (ref) => runtime.runPromise(request(WS_METHODS.pullRequestsLinkedThreads, ref)),
    linkPullRequest: (threadId, { host, repository, number, url }) =>
      runtime.runPromise(
        linkThreadPullRequest({
          threadId,
          host,
          repository,
          number,
          url,
          source: "manual",
        }).pipe(Effect.asVoid),
      ),
    unlinkPullRequest: (threadId, { host, repository, number }) =>
      runtime.runPromise(
        unlinkThreadPullRequest({ threadId, host, repository, number }).pipe(Effect.asVoid),
      ),
    watchPullRequest: (threadId, { host, repository, number }, news) =>
      runtime.runPromise(
        watchThreadPullRequest({
          threadId,
          host,
          repository,
          number,
          ...(typeof news === "boolean" ? { notify: news ? null : [] } : news),
        }).pipe(Effect.asVoid),
      ),
    pullRequestDetail: (ref) => runtime.runPromise(request(WS_METHODS.pullRequestsDetail, ref)),
    pullRequestDiff: async (ref) => {
      const prepared = await runtime.runPromise(
        Effect.flatMap(EnvironmentSupervisor, (supervisor) =>
          SubscriptionRef.get(supervisor.prepared),
        ),
      );
      if (Option.isNone(prepared)) throw new Error("The MC is not connected.");
      const { httpBaseUrl, httpAuthorization } = prepared.value;
      const bearerToken = httpAuthorization?._tag === "Bearer" ? httpAuthorization.token : null;
      return readPullRequestDiff((cursor) =>
        fetchPullRequestDiff(
          { httpBaseUrl, bearerToken },
          { ...ref, ...(cursor ? { cursor } : {}) },
        ),
      );
    },
    pullRequestActivity: (ref) => runtime.runPromise(request(WS_METHODS.pullRequestsActivity, ref)),
    replyToThread: (input) =>
      runtime.runPromise(request(WS_METHODS.pullRequestsReplyToThread, input).pipe(Effect.asVoid)),
    setThreadResolution: (input) =>
      runtime.runPromise(
        request(WS_METHODS.pullRequestsSetThreadResolution, input).pipe(Effect.asVoid),
      ),
    runPullRequestAction: (input) =>
      runtime.runPromise(request(WS_METHODS.pullRequestsRunAction, input).pipe(Effect.asVoid)),
    reviewerCandidates: (input) =>
      runtime.runPromise(request(WS_METHODS.pullRequestsReviewerCandidates, input)),
    requestReviewers: (input) =>
      runtime.runPromise(
        request(WS_METHODS.pullRequestsRequestReviewers, input).pipe(Effect.asVoid),
      ),
    labelCandidates: (ref) =>
      runtime.runPromise(request(WS_METHODS.pullRequestsLabelCandidates, ref)),
    setLabels: (input) =>
      runtime.runPromise(request(WS_METHODS.pullRequestsSetLabels, input).pipe(Effect.asVoid)),
    publishRepository: (input) =>
      runtime.runPromise(request(WS_METHODS.sourceControlPublishRepository, input)),
    reviewDiff: (cwd, baseRef, ignoreWhitespace) =>
      runtime.runPromise(
        request(WS_METHODS.reviewGetDiffPreview, {
          cwd: FolderPath.make(cwd),
          ...(baseRef === null ? {} : { baseRef: text(baseRef) }),
          ignoreWhitespace,
        }).pipe(Effect.map(({ sources }) => reviewSourceDiff(sources, baseRef))),
      ),
    branchCommits: (cwd) =>
      runtime.runPromise(request(WS_METHODS.reviewGetBranchCommits, { cwd: FolderPath.make(cwd) })),
    commitDiff: (cwd, sha, ignoreWhitespace) =>
      runtime.runPromise(
        request(WS_METHODS.reviewGetCommitDiff, {
          cwd: FolderPath.make(cwd),
          sha: text(sha),
          ignoreWhitespace,
        }).pipe(
          Effect.map(({ commit, source }) => ({
            commit,
            // No file of a commit is untracked, so none is left out unsaid.
            diff: { diff: source.diff, truncated: source.truncated, files: source.files ?? [] },
          })),
        ),
      ),
    commitLink: (cwd, url) =>
      runtime.runPromise(
        request(WS_METHODS.reviewGetCommitLink, { cwd: FolderPath.make(cwd), url }).pipe(
          Effect.map(({ link }) => link),
        ),
      ),
  };
}
