// The fake's side of src/featureClient.ts: an in-memory answer for each
// request the feature areas make. Scenarios shape it through `ctx.fake.server`
// (or swap one method with `ctx.fake.override`).
import {
  DEFAULT_SERVER_SETTINGS,
  type GitActionProgressEvent,
  type GitStackedAction,
  type PreviewSessionSnapshot,
  type PullRequestActionInput,
  type PullRequestActivity,
  type PullRequestDetail,
  type PullRequestAction,
  type PullRequestListEntry,
  type ProviderInstanceMutation,
  type ReviewCommit,
  type ReviewCommitLinkResult,
  ReviewCommitUnavailableError,
  type ServerProvider,
  type ServerSettings,
  type VcsStatusResult,
} from "@hal-c2/contracts";

import type { OrchestrationShellSnapshot } from "../../src/connection.ts";
import type { ReviewDiff, TuiFeatureClient } from "../../src/featureClient.ts";

/** The MC's refusal of a commit the checkout does not have (`HalC2.Review.Commits`). */
const commitNotFound = (cwd: string, hash: string) =>
  new ReviewCommitUnavailableError({
    operation: "review.getCommitDiff",
    cwd,
    reason: "commit-not-found",
    detail: `This checkout does not have the commit ${hash}.`,
  });

/** What the fake MC holds for the feature areas. */
export interface FakeServer {
  /** Files written through `writeFile`, by `cwd:relativePath`. */
  readonly written: Map<string, string>;
  /** Every configured provider, as `refreshProviders` and the config report them. */
  providers: ServerProvider[];
  /** What a refresh finds: replaces `providers` when the next refresh runs. */
  afterRefresh: ServerProvider[] | null;
  /** How an update ends: the providers it leaves, or the reason it fails. */
  update: { providers: ServerProvider[] } | { error: string } | null;
  settings: ServerSettings;
  /** The instance mutations `updateSettings` carried, in order. */
  readonly instanceMutations: ProviderInstanceMutation[];
  /** The open previews of every thread. */
  previews: PreviewSessionSnapshot[];
  /** The repository's worktrees besides the main checkout. */
  worktrees: Array<{ path: string; refName: string }>;
  /** The diff against a base, by `<baseRef>:all` or `<baseRef>:no-whitespace`; a text is whole. */
  readonly reviewDiffs: Map<string, string | ReviewDiff>;
  /** The branch's commits, newest first, with each one's diff; an Error is what the MC refuses with. */
  branchCommits: Array<ReviewCommit & { readonly diff: string | Error }>;
  /** What the MC says each link is of; one not here is no commit's. */
  readonly commitLinks: Map<string, NonNullable<ReviewCommitLinkResult["link"]>>;
  readonly pullRequestActions: FakePullRequestActions;
  /** Pull requests on the provider, found by number from any reference. */
  pullRequests: Array<{
    number: number;
    title: string;
    url: string;
    baseBranch: string;
    headBranch: string;
    state: "open" | "closed" | "merged";
  }>;
}

/**
 * The host's side of one pull request's actions. The MC proves what the host allows and how it
 * words a refusal; this plays that back so the client's part (what it offers, what it sends,
 * what it tells the user) can be checked.
 */
export interface FakePullRequestActions {
  entry: PullRequestListEntry | null;
  detail: PullRequestDetail | null;
  /** The actions the host reports for the viewer. */
  viewerActions: string[];
  /** Maintainer edits as the host holds them now; null where it offers no choice. */
  maintainerEdits: boolean | null;
  /** What the next read of the pull request shows, once, as a page loaded earlier saw it. */
  staleMaintainerEdits: boolean | null;
  /** What the next listing could not read: a project's error, as the host words it. */
  listErrors: Array<{ projectTitle: string; message: string }>;
  /**
   * Pull requests by the repository name the host holds them under. With `remoteRepository`
   * set the listing answers only that repository's, as the MC does for a project's remote.
   */
  repositories: Record<string, PullRequestListEntry[]>;
  remoteRepository: string | null;
  /** The pull request's newest commit when it is no longer the one the detail was read at. */
  pushed: string | null;
  /** The host's refusal of the next write, worded as the host words it. */
  refuse: string | null;
  /** Every action the client sent. */
  readonly ran: PullRequestActionInput[];
  /** The viewer holds only read access: the host refuses reviewer and label changes. */
  readOnly: boolean;
  /** Who may be asked to review; `isRequested` is what the host holds now. */
  reviewers: Array<{ id: string; login: string; kind: "user" | "team"; isRequested: boolean }>;
  /** How many of them a listing answers without a query; null for all. A query finds any. */
  reviewerPage: number | null;
  /** Its changes and its conversation, as the MC reads them from the host. */
  diff: ReviewDiff | null;
  activity: PullRequestActivity | null;
  /** The replies sent, by thread. */
  replies: Array<{ threadId: string; body: string }>;
  /** The repository's labels; `isApplied` is what the pull request wears now. */
  labels: Array<{ name: string; isApplied: boolean }>;
}

/** The fake's shell, which project changes rewrite and push like the MC does. */
export interface FakeShellPort {
  readonly get: () => OrchestrationShellSnapshot;
  readonly push: (snapshot: OrchestrationShellSnapshot) => void;
  /** The checkout's status, as the status stream last delivered it. */
  readonly vcs: () => VcsStatusResult | null;
  readonly setVcs: (status: VcsStatusResult) => void;
}

const PHASES: Record<GitStackedAction, ReadonlyArray<"commit" | "push" | "pr">> = {
  commit: ["commit"],
  push: ["push"],
  create_pr: ["push", "pr"],
  commit_push: ["commit", "push"],
  commit_push_pr: ["commit", "push", "pr"],
};
const PHASE_LABELS = { commit: "Committing", push: "Pushing", pr: "Creating pull request" };
const HOOKS = {
  commit: { name: "pre-commit", output: "lint-staged: 2 files checked" },
  push: { name: "pre-push", output: "tests: 42 passed" },
} as const;

/** What the MC streams while a stacked action runs: each phase, and the hooks git fires in it. */
/** What the host's reply to an action says of the pull request. */
export const REPLIES: Partial<
  Record<
    PullRequestAction,
    Partial<Pick<PullRequestListEntry, "state" | "isDraft" | "autoMergeEnabled">>
  >
> = {
  merge: { state: "merged" },
  close: { state: "closed" },
  ready: { isDraft: false },
  "enable-auto-merge": { autoMergeEnabled: true },
};

export function fakeGitProgress(input: {
  readonly cwd: string;
  readonly action: GitStackedAction;
}): GitActionProgressEvent[] {
  const base = { actionId: "fake-action", cwd: input.cwd, action: input.action };
  const phases = PHASES[input.action];
  const events: unknown[] = [{ ...base, kind: "action_started", phases }];
  for (const phase of phases) {
    events.push({ ...base, kind: "phase_started", phase, label: PHASE_LABELS[phase] });
    if (phase === "pr") continue;
    const hook = HOOKS[phase];
    events.push(
      { ...base, kind: "hook_started", hookName: hook.name },
      { ...base, kind: "hook_output", hookName: hook.name, stream: "stdout", text: hook.output },
      { ...base, kind: "hook_finished", hookName: hook.name, exitCode: 0, durationMs: 12 },
    );
  }
  return events as GitActionProgressEvent[];
}

/** `#42`, `gh pr checkout 42` and `https://…/pull/42` all name pull request 42. */
const pullRequestNumber = (reference: string): number | null => {
  const match = /(?:\/pull\/|#|checkout\s+)(\d+)\s*$/.exec(reference.trim());
  return match ? Number(match[1]) : null;
};

export function fakeFeatureClient(shell: FakeShellPort): {
  client: TuiFeatureClient;
  server: FakeServer;
} {
  const server: FakeServer = {
    written: new Map(),
    providers: [],
    afterRefresh: null,
    update: null,
    settings: DEFAULT_SERVER_SETTINGS,
    instanceMutations: [],
    previews: [],
    worktrees: [],
    pullRequests: [],
    pullRequestActions: {
      entry: null,
      detail: null,
      viewerActions: [],
      maintainerEdits: null,
      staleMaintainerEdits: null,
      listErrors: [],
      repositories: {},
      remoteRepository: null,
      pushed: null,
      refuse: null,
      ran: [],
      readOnly: false,
      reviewers: [],
      reviewerPage: null,
      diff: null,
      activity: null,
      replies: [],
      labels: [],
    },
    reviewDiffs: new Map(),
    branchCommits: [],
    commitLinks: new Map(),
  };
  let previewCount = 0;
  const status = () => {
    const current = shell.vcs();
    if (!current) throw new Error("not a repository");
    return current;
  };
  const pullRequest = (reference: string) => {
    const found = server.pullRequests.find(
      (candidate) => candidate.number === pullRequestNumber(reference),
    );
    if (!found) throw new Error(`no pull request for "${reference}"`);
    return found;
  };
  const hostRefusal = (detail: string) =>
    Object.assign(new Error(`Pull request operation failed: ${detail}`), { detail });
  const client: TuiFeatureClient = {
    refreshVcsStatus: async () => status(),
    reviewDiff: async (_cwd, baseRef, ignoreWhitespace) => {
      const scope = `${baseRef ?? "working-tree"}:${ignoreWhitespace ? "no-whitespace" : "all"}`;
      const diff = server.reviewDiffs.get(scope) ?? "";
      return typeof diff === "string" ? { diff, truncated: false, files: [] } : diff;
    },
    branchCommits: async () => ({
      commits: server.branchCommits.map(({ diff: _diff, ...commit }) => commit),
      truncated: false,
      baseRef: "main" as never,
    }),
    commitDiff: async (cwd, sha) => {
      const found = server.branchCommits.find((commit) => commit.sha.startsWith(sha));
      if (!found) throw commitNotFound(cwd, sha);
      if (found.diff instanceof Error) throw found.diff;
      const { diff, ...commit } = found;
      return { commit, diff: { diff, truncated: false, files: [] } };
    },
    commitLink: async (_cwd, url) => server.commitLinks.get(url) ?? null,
    createRef: async (_cwd, refName) => {
      shell.setVcs({ ...status(), refName, isDefaultRef: false, hasUpstream: false } as never);
      return refName;
    },
    createWorktree: async (cwd, _baseRef, newRef) => {
      const worktree = { path: `${cwd}-worktrees/${newRef.replaceAll("/", "-")}`, refName: newRef };
      server.worktrees = [...server.worktrees, worktree];
      return worktree as never;
    },
    removeWorktree: async (_cwd, path) => {
      server.worktrees = server.worktrees.filter((worktree) => worktree.path !== path);
    },
    initRepository: async () => {
      shell.setVcs({
        isRepo: true,
        hasPrimaryRemote: false,
        isDefaultRef: true,
        refName: "main",
        hasWorkingTreeChanges: false,
        workingTree: { files: [], insertions: 0, deletions: 0 },
        hasUpstream: false,
        aheadCount: 0,
        behindCount: 0,
        pr: null,
      } as never);
    },
    resolvePullRequest: async (_cwd, reference) => pullRequest(reference) as never,
    preparePullRequest: async (input) => {
      const found = pullRequest(input.reference);
      return {
        pullRequest: found,
        branch: found.headBranch,
        worktreePath:
          input.mode === "worktree" ? `${input.cwd}-worktrees/pr-${found.number}` : null,
        isOnPullRequestHead: true,
      } as never;
    },
    listPullRequests: async (_projectId, { state = "open" } = {}) => {
      const { entry, listErrors, repositories, remoteRepository } = server.pullRequestActions;
      const entries =
        remoteRepository !== null ? (repositories[remoteRepository] ?? []) : entry ? [entry] : [];
      return {
        entries: entries.filter((each) => state === "all" || each.state === state),
        errors: listErrors.map((error) => ({ projectId: "p1", ...error })) as never,
        providers: [],
      };
    },
    linkedThreads: async () => ({ threads: [] }) as never,
    linkPullRequest: async () => {},
    unlinkPullRequest: async () => {},
    watchPullRequest: async () => {},
    pullRequestDiff: async () => {
      const { diff } = server.pullRequestActions;
      if (!diff) throw hostRefusal("The changes could not be read.");
      return diff;
    },
    pullRequestActivity: async () => {
      const { activity } = server.pullRequestActions;
      if (!activity) throw hostRefusal("The conversation could not be read.");
      return activity;
    },
    replyToThread: async ({ threadId, body }) => {
      server.pullRequestActions.replies.push({ threadId, body });
    },
    setThreadResolution: async ({ threadId, resolved }) => {
      const world = server.pullRequestActions;
      const settled = <T extends { id: string }>(thread: T): T =>
        thread.id === threadId ? { ...thread, isResolved: resolved } : thread;
      world.activity = {
        ...world.activity!,
        reviewThreads: world.activity!.reviewThreads.map(settled),
        overviewThreads: (world.activity!.overviewThreads ?? []).map(settled),
      };
    },
    pullRequestDetail: async () => {
      const world = server.pullRequestActions;
      if (!world.detail) throw new Error("no such pull request");
      const shown = world.staleMaintainerEdits ?? world.maintainerEdits;
      world.staleMaintainerEdits = null;
      const edits = world.maintainerEdits === null ? null : shown;
      return {
        ...world.detail,
        viewerPermissions: {
          ...world.detail.viewerPermissions,
          actions: [
            ...world.viewerActions,
            ...(edits === null ? [] : [edits ? "stop-maintainer-edits" : "allow-maintainer-edits"]),
          ],
        },
        ...(edits === null
          ? {}
          : {
              maintainerEdits: {
                allowed: edits,
                notice:
                  "Letting maintainers edit the branch also gives the branch's workflows access to the repository's secrets.",
              },
            }),
      } as PullRequestDetail;
    },
    runPullRequestAction: async (input) => {
      const world = server.pullRequestActions;
      world.ran.push(input);
      const refusal = (detail: string) =>
        Object.assign(new Error(`Pull request operation runAction failed: ${detail}`), { detail });
      if (world.refuse) throw refusal(world.refuse);
      // As the MC words it (`HalC2.PullRequests.SeenCommit`); a client naming no commit is let by.
      if (world.pushed && input.expectedHeadSha && input.expectedHeadSha !== world.pushed) {
        const kept =
          input.action === "merge" ? "it was not merged" : "auto-merge was not turned on";
        throw refusal(
          `There are new commits since you read this, so ${kept}. Refresh it before trying again.`,
        );
      }
      if (input.action === "allow-maintainer-edits" || input.action === "stop-maintainer-edits") {
        const allow = input.action === "allow-maintainer-edits";
        if (world.maintainerEdits === allow) {
          throw refusal(
            allow
              ? "Maintainers can already edit this branch."
              : "Maintainers already can't edit this branch.",
          );
        }
        world.maintainerEdits = allow;
      }
      // The MC puts the host's reply in what it holds: the list and the pull request itself.
      const change = REPLIES[input.action as PullRequestAction];
      if (change && world.entry) world.entry = { ...world.entry, ...change };
      if (change && world.detail) world.detail = { ...world.detail, ...change };
    },
    reviewerCandidates: async ({ query }) => {
      // Whoever is asked already leads, as github.ex lists them; a query reaches everyone.
      const { reviewers, reviewerPage } = server.pullRequestActions;
      const listed = [
        ...reviewers.filter((reviewer) => reviewer.isRequested),
        ...reviewers.filter((reviewer) => !reviewer.isRequested),
      ].filter((reviewer) => !query || reviewer.login.includes(query));
      const page = listed.slice(0, reviewerPage ?? listed.length);
      return {
        candidates: page.map((reviewer) => ({ ...reviewer, name: null, avatarUrl: null })) as never,
        truncated: page.length < listed.length,
      };
    },
    requestReviewers: async (input) => {
      const world = server.pullRequestActions;
      if (world.readOnly) {
        throw hostRefusal("You need write access on this repository to ask for a review.");
      }
      if (world.refuse) throw hostRefusal(world.refuse);
      for (const { id } of input.reviewers) {
        const reviewer = world.reviewers.find((candidate) => candidate.id === id);
        if (reviewer) reviewer.isRequested = input.requested;
      }
    },
    labelCandidates: async () => ({
      candidates: server.pullRequestActions.labels.map((label) => ({
        ...label,
        color: null,
        description: null,
      })) as never,
      truncated: false,
    }),
    setLabels: async (input) => {
      const world = server.pullRequestActions;
      if (world.readOnly) {
        throw hostRefusal("You need triage access on this repository to change its labels.");
      }
      if (world.refuse) throw hostRefusal(world.refuse);
      for (const name of input.labels) {
        const label = world.labels.find((candidate) => candidate.name === name);
        if (label) label.isApplied = input.applied;
      }
    },
    publishRepository: async (input) => {
      const remoteUrl = `git@github.com:${input.repository}.git`;
      shell.setVcs({ ...status(), hasPrimaryRemote: true, hasUpstream: true } as never);
      return {
        repository: {
          provider: input.provider,
          nameWithOwner: input.repository,
          url: `https://github.com/${input.repository}`,
          sshUrl: remoteUrl,
        },
        remoteName: "origin",
        remoteUrl,
        branch: status().refName ?? "main",
        status: "pushed",
      } as never;
    },
    writeFile: async (cwd, relativePath, contents) => {
      server.written.set(`${cwd}:${relativePath}`, contents);
    },
    refreshProviders: async () => {
      if (server.afterRefresh) server.providers = server.afterRefresh;
      server.afterRefresh = null;
      return server.providers;
    },
    updateProvider: async () => {
      if (!server.update) throw new Error("nothing to update");
      if ("error" in server.update) throw new Error(server.update.error);
      server.providers = server.update.providers;
      return server.providers;
    },
    updateSettings: async (patch, mutation) => {
      let providerInstances = server.settings.providerInstances;
      if (mutation) {
        server.instanceMutations.push(mutation);
        const { [mutation.instanceId]: _removed, ...rest } = providerInstances;
        providerInstances =
          mutation.operation === "remove"
            ? (rest as typeof providerInstances)
            : { ...providerInstances, [mutation.instanceId]: mutation.instance };
      }
      server.settings = { ...server.settings, ...patch, providerInstances } as ServerSettings;
      return server.settings;
    },
    updateProject: async (projectId, change) => {
      const current = shell.get();
      shell.push({
        ...current,
        projects: current.projects.map((project) =>
          project.id === projectId ? { ...project, ...change } : project,
        ),
      } as OrchestrationShellSnapshot);
    },
    // The MC drops the project and its threads from the shell; nothing on disk changes.
    deleteProject: async (projectId) => {
      const current = shell.get();
      shell.push({
        ...current,
        projects: current.projects.filter((project) => project.id !== projectId),
        threads: current.threads.filter((thread) => thread.projectId !== projectId),
      } as OrchestrationShellSnapshot);
    },
    listPreviews: async (threadId) =>
      server.previews.filter((preview) => preview.threadId === threadId),
    openPreview: async (threadId, url) => {
      // The MC's own rule (`HalC2.Preview.validate_scheme`): an absolute http(s) address with a host.
      const match = /^([A-Za-z][A-Za-z\d+.-]*):\/\/([^/?#]*)/.exec(url.trim());
      const scheme = match?.[1]?.toLowerCase();
      if (scheme !== "http" && scheme !== "https") {
        throw new Error(`Invalid preview URL (unsupported-protocol: ${scheme ?? "none"}:)`);
      }
      if (!match?.[2]) throw new Error("Invalid preview URL (parse)");
      previewCount += 1;
      const preview = {
        threadId,
        tabId: `tab-${previewCount}`,
        navStatus: { _tag: "Success", url, title: url },
        canGoBack: false,
        canGoForward: false,
        updatedAt: "2026-07-15T12:00:00.000Z",
      } as unknown as PreviewSessionSnapshot;
      server.previews = [...server.previews, preview];
      return preview;
    },
    refreshPreview: async () => {},
    closePreview: async (threadId, tabId) => {
      server.previews = server.previews.filter(
        (preview) => !(preview.threadId === threadId && preview.tabId === tabId),
      );
    },
  };
  return { client, server };
}
