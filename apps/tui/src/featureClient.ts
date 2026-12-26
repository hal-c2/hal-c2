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
  type PullRequestLabelCandidateList,
  type PullRequestLabelChangeInput,
  type PullRequestReviewerCandidateList,
  type PullRequestReviewerRequestInput,
  type PullRequestDetail,
  type PullRequestListEntry,
  type PullRequestListProjectError,
  type PullRequestProviderSummary,
  type PullRequestRef,
  type SourceControlPublishRepositoryInput,
  type SourceControlPublishRepositoryResult,
  type ThreadId,
  type VcsCreateWorktreeResult,
  type VcsStatusResult,
} from "@hal-c2/contracts";
import { deleteProject, updateProject } from "@hal-c2/client-runtime/operations";
import { request } from "@hal-c2/client-runtime/rpc";
import * as Effect from "effect/Effect";

import type { TuiRuntime } from "./connection.ts";

/** A listing as the terminal needs it: rows, projects the MC could not read, and hosts it cannot reach. */
export interface PullRequestListing {
  readonly entries: ReadonlyArray<PullRequestListEntry>;
  readonly errors: ReadonlyArray<PullRequestListProjectError>;
  /** Only the providers that are not configured; `detail` says which credential is missing. */
  readonly providers: ReadonlyArray<PullRequestProviderSummary>;
}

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
  /** Change a project's name, trust, workspace default or scripts (`project.update`). */
  readonly updateProject: (
    projectId: ProjectId,
    change: {
      readonly title?: string;
      readonly scripts?: ReadonlyArray<ProjectScript>;
      /** Where the project's new threads start; null follows the environment. */
      readonly defaultThreadEnvMode?: "local" | "worktree" | null;
      readonly trusted?: boolean;
    },
  ) => Promise<void>;
  /** Forget a project and its threads; its folder is not touched (`project.delete`). */
  readonly deleteProject: (projectId: ProjectId) => Promise<void>;
  /** The thread's open previews (`preview.list`). */
  readonly listPreviews: (threadId: ThreadId) => Promise<ReadonlyArray<PreviewSessionSnapshot>>;
  readonly openPreview: (threadId: ThreadId, url: string) => Promise<PreviewSessionSnapshot>;
  readonly refreshPreview: (threadId: ThreadId, tabId: string) => Promise<void>;
  readonly closePreview: (threadId: ThreadId, tabId: string) => Promise<void>;
  /** Read a checkout's status again now (`vcs.refreshStatus`). */
  readonly refreshVcsStatus: (cwd: string) => Promise<VcsStatusResult>;
  /** Create a branch and, by default, switch the checkout to it (`vcs.createRef`). */
  readonly createRef: (cwd: string, refName: string) => Promise<string>;
  /** A new worktree on a new branch off `baseRef`; the server picks its path (`vcs.createWorktree`). */
  readonly createWorktree: (
    cwd: string,
    baseRef: string,
    newRef: string,
  ) => Promise<VcsCreateWorktreeResult["worktree"]>;
  /** Remove a worktree's folder; its branch stays (`vcs.removeWorktree`). */
  readonly removeWorktree: (cwd: string, path: string) => Promise<void>;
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
  /** The project's open pull requests (`pullRequests.list`), with what the MC could not read. */
  readonly listPullRequests: (projectId: ProjectId) => Promise<PullRequestListing>;
  /** One pull request with what its host and this viewer allow (`pullRequests.detail`). */
  readonly pullRequestDetail: (ref: PullRequestRef) => Promise<PullRequestDetail>;
  /** Merge, close, mark ready, allow maintainer edits… (`pullRequests.runAction`). */
  readonly runPullRequestAction: (input: PullRequestActionInput) => Promise<void>;
  /** Who may be asked to review, and who already was (`pullRequests.reviewerCandidates`). */
  readonly reviewerCandidates: (ref: PullRequestRef) => Promise<PullRequestReviewerCandidateList>;
  /** Ask for a review, or take the request back (`pullRequests.requestReviewers`). */
  readonly requestReviewers: (input: PullRequestReviewerRequestInput) => Promise<void>;
  /** The repository's labels and which this pull request wears (`pullRequests.labelCandidates`). */
  readonly labelCandidates: (ref: PullRequestRef) => Promise<PullRequestLabelCandidateList>;
  /** Put labels on, or take them off (`pullRequests.setLabels`). */
  readonly setLabels: (input: PullRequestLabelChangeInput) => Promise<void>;
  /** Create the repository on a provider and make it the remote (`sourceControl.publishRepository`). */
  readonly publishRepository: (
    input: SourceControlPublishRepositoryInput,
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
  ) => Promise<string>;
}

const text = (value: string) => TrimmedNonEmptyString.make(value);

/**
 * The diff `reviewDiff` asked for from the MC's preview: its commits since the base
 * (`branch-range`), or with no base its uncommitted changes (`working-tree`).
 */
export const reviewSourceDiff = (
  sources: ReadonlyArray<{ readonly kind: string; readonly diff: string }>,
  baseRef: string | null,
): string => {
  const kind = baseRef === null ? "working-tree" : "branch-range";
  return sources.find((source) => source.kind === kind)?.diff ?? "";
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
    listPullRequests: (projectId) =>
      runtime.runPromise(
        request(WS_METHODS.pullRequestsList, { state: "open", projectId }).pipe(
          Effect.map(({ entries, errors, providers }) => ({
            entries,
            errors,
            providers: providers.filter((provider) => !provider.configured),
          })),
        ),
      ),
    pullRequestDetail: (ref) => runtime.runPromise(request(WS_METHODS.pullRequestsDetail, ref)),
    runPullRequestAction: (input) =>
      runtime.runPromise(request(WS_METHODS.pullRequestsRunAction, input).pipe(Effect.asVoid)),
    reviewerCandidates: (ref) =>
      runtime.runPromise(request(WS_METHODS.pullRequestsReviewerCandidates, ref)),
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
  };
}
