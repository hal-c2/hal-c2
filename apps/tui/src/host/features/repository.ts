import * as NodeCrypto from "node:crypto";

import {
  ThreadId,
  type PullRequestAction,
  type PullRequestDetail,
  type PullRequestLabelChangeInput,
  type PullRequestReviewerCandidate,
  type PullRequestReviewerRequestInput,
  type PullRequestListEntry,
  type PullRequestMergeMethod,
  type PullRequestUpdateMethod,
  type SourceControlProviderKind,
  type VcsListRefsResult,
  type VcsRef,
} from "@hal-c2/contracts";
import { resolveBranchSelectionTarget } from "@hal-c2/shared/git";
import * as Option from "effect/Option";

import {
  errorText,
  payloadField,
  type Feature,
  type FeatureKit,
  type FeatureWorkspace,
} from "./kit.ts";
import { behindReviewMenu, offersCommits, pickCommit } from "./commits.ts";
import { printable } from "../../controlCharacters.ts";
import { sigil } from "../../linkNames.ts";
import { isWorking } from "../../timeline.ts";
import type { DraftCheckout, PickRequest } from "../composerState.ts";
import { checkoutsOf, type CheckoutRow } from "../projectCheckouts.ts";
import { hostPluginOffText } from "../hostPlugins.ts";
import { projectKey } from "../sidebarState.ts";
import { linkedPullRequests, stateOf } from "./linkedPullRequests.ts";
import { pullRequestList, refOf } from "./pullRequestList.ts";
import { pullRequestNews } from "./pullRequestNews.ts";
import { pullRequestThreads } from "./pullRequestThreads.ts";
import { hasReviewThreads, reviewThreadsMenu } from "./reviewThreads.ts";
import { threadPullRequests } from "./threadPullRequests.ts";

const NEW = "__new__";

/** What a project offers of its host's pull requests, while the plugin that serves them runs. */
const pullRequestCommands = [
  {
    id: "repo.pullRequest",
    title: "Check out a pull request…",
    keywords: "pr review url",
    action: "repo.pullRequest",
  },
  {
    id: "repo.pullRequestActions",
    title: "Pull request actions…",
    keywords: "pr merge close draft ready reopen revert auto-merge maintainer edits",
    action: "repo.pullRequestActions",
  },
];
const PULL_REQUEST_ACTIONS = new Set([
  "repo.threadPullRequests",
  ...pullRequestCommands.map(({ action }) => action),
]);

/** A worktree of one of a project's checkouts, or, with no path, a checkout that was not read. */
interface WorktreeRow {
  /** The project's id on the checkout's machine, and the checkout's folder there. */
  readonly id: string | undefined;
  readonly cwd: string;
  readonly path: string | null;
  readonly label: string;
  readonly description: string;
}

/**
 * The repository behind the open thread, beyond the panel's stacked actions:
 * branches (switch, create), worktrees (create, remove), a pull request
 * checked out from any reference, `init`, the providers the server found, and
 * publishing to one. Each is a palette command that asks what it needs.
 */
export function createRepositoryFeature(kit: FeatureKit): Feature {
  const { client, store } = kit;
  const cwd = () => kit.workspace()?.cwd ?? null;
  const status = () => store.getState().vcsStatus;
  const isRepo = () => status()?.isRepo === true;
  const linked = linkedPullRequests(kit);

  const report = <T>(promise: Promise<T>, done: (value: T) => string, failed: string) =>
    kit.track(
      promise.then(
        (value) => kit.status(done(value), "success"),
        (error: unknown) => kit.status(`${failed}: ${errorText(error)}`, "error"),
      ),
    );

  // --- branches --------------------------------------------------------------

  /**
   * A menu of the refs of `where`; while it is open it is made again after each reconnect.
   * `what` names what it lists, for when that fails.
   */
  const refsMenu = (
    where: string,
    what: string,
    menu: (listed: VcsListRefsResult) => PickRequest,
    /** Calls back when what the menu says of the refs may have changed; returns the way to stop. */
    watch: (changed: () => void) => () => void = () => () => {},
    /** The project `where` is a checkout of, when another machine may have a folder of that path. */
    projectId?: string,
  ) =>
    kit.track(
      client.listRefs(where, undefined, projectId).then(
        (listed) => {
          let refs = listed;
          let shown = menu(refs);
          const update = kit.menu({
            ...shown,
            onChoose: (value) => shown.onChoose(value),
            onClose: () => stop(),
          });
          const again = () => {
            shown = menu(refs);
            update({ options: shown.options });
          };
          const unfollow = client.followRefs(
            where,
            (next) => {
              refs = next;
              again();
            },
            projectId,
          );
          const unwatch = watch(again);
          const stop = () => {
            unfollow();
            unwatch();
          };
        },
        (error: unknown) => kit.status(`Could not list ${what}: ${errorText(error)}`, "error"),
      ),
    );

  const threadWorking = () => {
    const { detail, selection } = store.getState();
    return detail !== null && detail.id === selection?.id && isWorking(detail);
  };
  /** Calls back when a turn of the open thread starts or ends. */
  const watchTurn = (changed: () => void) => {
    let working = threadWorking();
    return store.subscribe(() => {
      if (threadWorking() === working) return;
      working = !working;
      changed();
    });
  };

  const switchRef = () => {
    const workspace = kit.workspace();
    if (!workspace) return;
    const where = workspace.cwd;
    /** Another checkout's branch: git refuses to switch to it here, so the thread goes there. */
    const elsewhere = (ref: VcsRef) => !ref.current && !!ref.worktreePath;
    const moveTo = async (ref: VcsRef) => {
      const project = store
        .getState()
        .shell?.projects.find((candidate) => candidate.id === workspace.projectId);
      const folder = project?.workspaceRoot ?? where;
      // The menu lists the branches as the thread's checkout has them, and only a list from
      // the project's folder says which one is out there.
      const inProject = workspace.worktree
        ? (await client.listRefs(folder)).refs.find((candidate) => candidate.name === ref.name)
        : ref;
      const { nextWorktreePath } = resolveBranchSelectionTarget({
        activeProjectCwd: folder,
        activeWorktreePath: workspace.worktree ? where : null,
        refName: { ...ref, current: inProject?.current === true },
      });
      await client.moveThreadToCheckout(ThreadId.make(workspace.threadId), {
        branch: ref.name,
        worktreePath: nextWorktreePath,
      });
      return `The thread now works on ${ref.name} in ${nextWorktreePath ?? "the project folder"}.`;
    };
    const menu = (listed: VcsListRefsResult): PickRequest => ({
      title: "branch",
      searchable: true,
      options: [
        {
          label: "＋ New branch…",
          description: `Create it from ${status()?.refName ?? "the current commit"} and switch to it.`,
          value: NEW,
          command: true,
        },
        // A remote branch is switched to by its own name: the MC checks out a local
        // branch tracking it, or refuses, and never detaches HEAD.
        ...listed.refs.map((ref) => ({
          label: ref.name,
          description: ref.current
            ? "current"
            : ref.worktreePath
              ? threadWorking()
                ? `once the turn ends · in a worktree: ${ref.worktreePath}`
                : `in a worktree: ${ref.worktreePath}`
              : ref.isRemote === true
                ? "remote branch"
                : "local branch",
          value: ref.name,
          disabled: elsewhere(ref) && threadWorking(),
        })),
      ],
      index: 1,
      onChoose: (name) => {
        if (name !== NEW) {
          const ref = listed.refs.find((candidate) => candidate.name === name);
          if (ref && elsewhere(ref)) {
            void report(moveTo(ref), (moved) => moved, "Could not move the thread");
            return;
          }
          void report(client.switchRef(where, name), () => `Switched to ${name}.`, "Switch failed");
          return;
        }
        kit.ask({
          label: "new branch",
          placeholder: "Like fix/login",
          onSubmit: (branch) => {
            if (branch === "") return;
            void report(
              client.createRef(where, branch),
              (created) => `Created ${created} and switched to it.`,
              "Could not create the branch",
            );
          },
        });
      },
    });
    void refsMenu(where, "branches", menu, watchTurn);
  };

  // --- review against a base -----------------------------------------------------

  /** A base ref, then whether whitespace counts: the diff opens in the viewer. */
  const review = () => {
    const where = cwd();
    if (!where) return;
    void refsMenu(where, "branches", (listed) => ({
      title: "compare against",
      searchable: true,
      returnMode: behindReviewMenu(kit),
      options: listed.refs
        .filter((ref) => !ref.current)
        .map((ref) => ({
          label: ref.name,
          description: ref.isDefault ? "default branch" : "",
          value: ref.name,
        })),
      index: Math.max(
        0,
        listed.refs.filter((ref) => !ref.current).findIndex((ref) => ref.isDefault),
      ),
      onChoose: (base) =>
        kit.menu({
          title: `changes since ${base}`,
          returnMode: behindReviewMenu(kit),
          options: [
            { label: "Every change", description: "Whitespace included.", value: "all" },
            {
              label: "Ignore whitespace",
              description: "Leave out lines that differ only in spacing.",
              value: "ignore",
            },
          ],
          onChoose: (mode) =>
            kit.showDiff({
              label: `${base}…${status()?.refName ?? "HEAD"}${mode === "ignore" ? " · no whitespace" : ""}`,
              load: () => client.reviewDiff(where, base, mode === "ignore"),
            }),
        }),
    }));
  };

  /** The uncommitted changes (untracked files too), whitespace counted or not, in the viewer. */
  const reviewWorkingTree = () => {
    const where = cwd();
    if (!where) return;
    kit.menu({
      title: "uncommitted changes",
      returnMode: behindReviewMenu(kit),
      options: [
        { label: "Every change", description: "Whitespace included.", value: "all" },
        {
          label: "Ignore whitespace",
          description: "Leave out lines that differ only in spacing.",
          value: "ignore",
        },
      ],
      onChoose: (mode) =>
        kit.showDiff({
          label: `uncommitted${mode === "ignore" ? " · no whitespace" : ""}`,
          load: () => client.reviewDiff(where, null, mode === "ignore"),
        }),
    });
  };

  // --- worktrees -------------------------------------------------------------

  /**
   * The worktrees of the open thread's project: its own checkout's at once, then those of the
   * project's other checkouts, on any machine, as each of them answers.
   */
  const worktrees = () => {
    const workspace = kit.workspace();
    if (!workspace) return;
    const where = workspace.cwd;
    const projects = store.getState().shell?.projects ?? [];
    const project = projects.find((candidate) => candidate.id === workspace.projectId);
    const others = (project ? checkoutsOf(projects, project) : []).filter(
      (checkout) => checkout.id !== project?.id,
    );
    /** What the other checkouts answered: their refs, or why they could not be read. */
    const answers = new Map<CheckoutRow, ReadonlyArray<VcsRef> | string>();
    const readOthers = (changed: () => void) => {
      let open = true;
      const take = (checkout: CheckoutRow, answer: ReadonlyArray<VcsRef> | string) => {
        answers.set(checkout, answer);
        if (open) changed();
      };
      for (const checkout of others)
        void client.listRefs(checkout.workspaceRoot, undefined, checkout.id).then(
          ({ refs }) => take(checkout, refs),
          (error: unknown) => take(checkout, errorText(error)),
        );
      return () => {
        open = false;
      };
    };

    const menu = (listed: VcsListRefsResult): PickRequest => {
      const own = { id: workspace.projectId ?? undefined, cwd: where, machine: project?.machine };
      const rows = [
        { ...own, answer: listed.refs as ReadonlyArray<VcsRef> | string },
        ...others.map((checkout) => ({
          id: checkout.id as string,
          cwd: checkout.workspaceRoot,
          machine: checkout.machine,
          answer: answers.get(checkout) ?? [],
        })),
      ].flatMap(({ id, cwd, machine, answer }): WorktreeRow[] => {
        // One machine alone needs no naming.
        const on = others.length > 0 && machine ? `${machine} · ` : "";
        if (typeof answer === "string")
          return [{ id, cwd, path: null, label: on + cwd, description: `Not read: ${answer}` }];
        return answer.flatMap(({ name, worktreePath: path }) =>
          path === null ? [] : [{ id, cwd, path, label: name, description: on + path }],
        );
      });
      const valueOf = (row: WorktreeRow) => JSON.stringify([row.id, row.cwd, row.path]);
      return {
        title: "worktrees",
        searchable: true,
        options: [
          {
            label: "＋ New worktree…",
            description: `A new branch off ${status()?.refName ?? "the current branch"}, in its own folder.`,
            value: NEW,
          },
          ...rows.map((row) => ({
            label: row.label,
            description: row.description,
            value: valueOf(row),
            disabled: row.path === null,
          })),
        ],
        onChoose: (value) => {
          if (value === NEW) {
            kit.ask({
              label: "worktree branch",
              placeholder: "The branch the worktree is created for",
              onSubmit: (branch) => {
                if (branch === "") return;
                void report(
                  client.createWorktree(where, status()?.refName ?? "HEAD", branch, own.id),
                  (worktree) => `Worktree for ${worktree.refName} at ${worktree.path}.`,
                  "Could not create the worktree",
                );
              },
            });
            return;
          }
          const row = rows.find((candidate) => valueOf(candidate) === value);
          if (!row || row.path === null) return;
          const { path, label, description: place } = row;
          kit.menu({
            title: `worktree ${label}`,
            options: [
              { label: "Keep it", description: place, value: "keep" },
              {
                label: "Remove the worktree",
                description: `Deletes ${place}; the branch ${label} stays.`,
                value: "remove",
              },
            ],
            onChoose: (choice) => {
              if (choice !== "remove") return;
              void report(
                client.removeWorktree(row.cwd, path, row.id),
                () => `Removed the worktree at ${place}; ${label} is kept.`,
                "Could not remove the worktree",
              );
            },
          });
        },
      };
    };
    void refsMenu(where, "worktrees", menu, readOthers, workspace.projectId ?? undefined);
  };

  // --- pull requests -----------------------------------------------------------

  /**
   * Checks the pull request out for a thread that does not exist yet, then opens the draft
   * that starts it: the MC links the two when the thread is launched with that id.
   */
  const startThreadOn = (workspace: FeatureWorkspace, projectId: string, reference: string) => {
    const threadId = ThreadId.make(NodeCrypto.randomUUID());
    kit.status("Checking out the pull request…", "busy");
    void kit.track(
      client
        .preparePullRequest(
          { cwd: workspace.cwd, reference, mode: "worktree", threadId },
          projectId,
        )
        .then(
          (prepared) => {
            kit.dispatch("thread.new", {
              projectKey: projectKey(projectId),
              checkout: {
                threadId,
                branch: prepared.branch,
                worktreePath: prepared.worktreePath,
              } satisfies DraftCheckout,
            });
            kit.status(
              `${sigil(prepared.pullRequest.url)}${prepared.pullRequest.number} is on ${prepared.branch}${prepared.isOnPullRequestHead ? "." : " (behind the pull request: local changes kept)."} Send a message to start the thread.`,
              "success",
            );
          },
          (error: unknown) => kit.status(`Checkout failed: ${errorText(error)}`, "error"),
        ),
    );
  };

  const checkOutPullRequest = () => {
    const workspace = kit.workspace();
    if (!workspace) return;
    const { projectId } = workspace;
    kit.ask({
      label: "pull request",
      placeholder: "A URL, #42, or a gh pr checkout line",
      onSubmit: (reference) => {
        if (reference === "") return;
        kit.status("Resolving the pull request…", "busy");
        void kit.track(
          client.resolvePullRequest(workspace.cwd, reference, projectId).then(
            (pullRequest) => {
              kit.status(
                `${sigil(pullRequest.url)}${pullRequest.number} ${pullRequest.title}`,
                "info",
              );
              kit.menu({
                // What is about to be checked out, before choosing where.
                title: `${sigil(pullRequest.url)}${pullRequest.number} ${pullRequest.title} · ${pullRequest.headBranch} → ${pullRequest.baseBranch}`,
                options: [
                  {
                    label: "Check out here",
                    description: `Switch this checkout to ${pullRequest.headBranch}.`,
                    value: "local",
                  },
                  {
                    label: "Check out in a worktree",
                    description: "Leave this checkout as it is.",
                    value: "worktree",
                  },
                  ...(projectId === null
                    ? []
                    : [
                        {
                          label: "Start a thread on it",
                          description: "In a worktree of its own, linked to the pull request.",
                          value: "thread",
                        },
                      ]),
                ],
                onChoose: (mode) => {
                  if (mode === "thread" && projectId !== null) {
                    startThreadOn(workspace, projectId, reference);
                    return;
                  }
                  void report(
                    client.preparePullRequest(
                      {
                        cwd: workspace.cwd,
                        reference,
                        mode: mode as "local" | "worktree",
                        threadId: workspace.threadId as ThreadId,
                      },
                      projectId,
                    ),
                    (prepared) =>
                      `${sigil(prepared.pullRequest.url)}${prepared.pullRequest.number} is on ${prepared.branch}${prepared.worktreePath ? ` in ${prepared.worktreePath}` : ""}${prepared.isOnPullRequestHead ? "." : " (behind the pull request: local changes kept)."}`,
                    "Checkout failed",
                  );
                },
              });
            },
            (error: unknown) =>
              kit.status(`No pull request for "${reference}": ${errorText(error)}`, "error"),
          ),
        );
      },
    });
  };

  // --- pull request actions ------------------------------------------------------

  /** What the MC said, without the operation's name in front of its reason. */
  const reasonText = (error: unknown) =>
    typeof error === "object" &&
    error !== null &&
    typeof (error as { detail?: unknown }).detail === "string"
      ? (error as { detail: string }).detail
      : errorText(error);

  const actionDone: Partial<Record<PullRequestAction, string>> = {
    merge: "Merged",
    ready: "Marked ready for review",
    draft: "Returned to draft",
    close: "Closed",
    reopen: "Reopened",
    "update-branch": "Updated the branch of",
    "enable-auto-merge": "Auto-merge is on for",
    "disable-auto-merge": "Auto-merge is off for",
    revert: "Opened a revert of",
    "approve-workflows": "Approved the workflows of",
    "allow-maintainer-edits": "Maintainers can now edit the branch of",
    "stop-maintainer-edits": "Maintainers can no longer edit the branch of",
  };

  const runPullRequestAction = (
    entry: PullRequestListEntry,
    action: PullRequestAction,
    extra: {
      mergeMethod?: PullRequestMergeMethod;
      updateMethod?: PullRequestUpdateMethod;
      expectedHeadSha?: string;
    } = {},
    notice?: string,
  ) => {
    const name = `${sigil(entry.url)}${entry.number}`;
    const startedOn = kit.workspace()?.threadId;
    const done = linked.begin(entry, action);
    kit.status(`Asking the host about ${name}…`, "busy");
    void kit.track(
      client
        .runPullRequestAction({
          projectId: entry.projectId,
          host: entry.host,
          repository: entry.repository,
          number: entry.number,
          action,
          ...extra,
        })
        .then(
          () => {
            done();
            kit.status(
              `${actionDone[action] ?? action} ${name}.${notice ? ` ${notice}` : ""}`,
              "success",
            );
          },
          // The host's own words: it says why, and what already holds. On another thread by
          // now, they need the pull request they are about.
          (error: unknown) => {
            done();
            const moved = kit.workspace()?.threadId !== startedOn;
            kit.status(`${moved ? `${name}: ` : ""}${reasonText(error)}`, "error");
          },
        ),
    );
  };

  /**
   * One candidate per press, the menu read again and opened again after each so several are
   * chosen in turn and the marks always show what the host holds. `asked` is the one the last
   * press was about, under the cursor again. Escape leaves it. A refusal is shown as the host
   * words it, and the menu is not reopened over it.
   */
  const reviewerMenu = (entry: PullRequestListEntry, asked?: string, told?: string) => {
    kit.status("Reading who may review…", "busy");
    void kit.track(
      client.reviewerCandidates(refOf(entry)).then(
        ({ candidates: loaded, truncated }) => {
          if (loaded.length === 0) {
            kit.status("Nobody else has access to this repository.", "info");
            return;
          }
          kit.status(
            told ??
              (truncated
                ? "This repository has more people with access than are listed here: type a name to look for the rest."
                : `Reviewers of ${sigil(entry.url)}${entry.number}: choose one to ask, or again to take the request back.`),
            told ? "success" : "info",
          );
          // A person and a team may share a name.
          const keyOf = (candidate: PullRequestReviewerCandidate) =>
            `${candidate.kind}:${candidate.id}`;
          const known = new Map(loaded.map((candidate) => [keyOf(candidate), candidate]));
          const options = () =>
            [...known].map(([value, candidate]) => ({
              label: `${candidate.isRequested ? "[x]" : "[ ]"} ${candidate.login}`,
              description: [candidate.kind === "team" ? "team" : "", candidate.name ?? ""]
                .filter(Boolean)
                .join(" · "),
              value,
            }));

          // The host is asked for what was typed, past the page it listed, one search at a
          // time: what is typed meanwhile is asked for next, and only the last of it.
          const wanted = { typed: "" };
          let searching = false;
          const search = async () => {
            if (searching) return;
            searching = true;
            try {
              for (let sent = ""; wanted.typed !== "" && wanted.typed !== sent;) {
                sent = wanted.typed;
                kit.status(`Looking for "${sent}" on the host…`, "busy");
                const found = await client.reviewerCandidates({ ...refOf(entry), query: sent });
                const more = found.candidates.filter((candidate) => !known.has(keyOf(candidate)));
                // They follow the loaded ones; the menu narrows them all.
                for (const candidate of more) known.set(keyOf(candidate), candidate);
                update({ options: options() });
                kit.status(
                  `${more.length > 0 ? `${more.length} more` : "Nobody else"} with access found for "${sent}".`,
                );
              }
            } catch (error) {
              kit.status(`The search for more people failed: ${reasonText(error)}`, "error");
            } finally {
              searching = false;
            }
          };

          const update = kit.menu({
            title: `${sigil(entry.url)}${entry.number} reviewers`,
            searchable: true,
            index: Math.max(0, asked ? [...known.keys()].indexOf(asked) : 0),
            options: options(),
            noMatchText: truncated
              ? "Nobody listed here matches that."
              : "Nobody with access matches that.",
            ...(truncated
              ? {
                  onSearch: (query: string) => {
                    wanted.typed = query.trim();
                    void kit.track(search());
                  },
                }
              : {}),
            onChoose: (value) => {
              const candidate = known.get(value);
              if (!candidate) return;
              const requested = !candidate.isRequested;
              kit.status("Asking the host…", "busy");
              void kit.track(
                client
                  .requestReviewers({
                    ...refOf(entry),
                    reviewers: [{ id: candidate.id, kind: candidate.kind }],
                    requested,
                  } as PullRequestReviewerRequestInput)
                  .then(
                    () =>
                      reviewerMenu(
                        entry,
                        value,
                        `${requested ? "Asked" : "Took back the request to"} ${candidate.login} for ${sigil(entry.url)}${entry.number}.`,
                      ),
                    (error: unknown) => kit.status(reasonText(error), "error"),
                  ),
              );
            },
          });
        },
        (error: unknown) =>
          kit.status(`The people with access could not be read: ${reasonText(error)}`, "error"),
      ),
    );
  };

  /** The reviewer menu's twin for labels: unselecting a label that is on takes it off. */
  const labelMenu = (entry: PullRequestListEntry, index = 0, told?: string) => {
    kit.status("Reading the labels…", "busy");
    void kit.track(
      client.labelCandidates(refOf(entry)).then(
        ({ candidates, truncated }) => {
          if (candidates.length === 0) {
            kit.status("This repository has no labels.", "info");
            return;
          }
          kit.status(
            told ??
              (truncated
                ? "This repository has more labels than are listed here. Apply the rest on the host."
                : `Labels of ${sigil(entry.url)}${entry.number}: choose one to put on, or again to take it off.`),
            told ? "success" : "info",
          );
          kit.menu({
            title: `${sigil(entry.url)}${entry.number} labels`,
            searchable: true,
            index,
            options: candidates.map((candidate) => ({
              label: `${candidate.isApplied ? "[x]" : "[ ]"} ${candidate.name}`,
              description: candidate.description ?? "",
              value: candidate.name,
            })),
            noMatchText: "No label matches that.",
            onChoose: (value) => {
              const at = candidates.findIndex((candidate) => candidate.name === value);
              const candidate = candidates[at];
              if (!candidate) return;
              const applied = !candidate.isApplied;
              kit.status("Asking the host…", "busy");
              void kit.track(
                client
                  .setLabels({
                    ...refOf(entry),
                    labels: [candidate.name],
                    applied,
                  } as PullRequestLabelChangeInput)
                  .then(
                    () =>
                      labelMenu(
                        entry,
                        at,
                        `${applied ? "Put the label" : "Took the label"} ${candidate.name} ${applied ? "on" : "off"} ${sigil(entry.url)}${entry.number}.`,
                      ),
                    (error: unknown) => kit.status(reasonText(error), "error"),
                  ),
              );
            },
          });
        },
        (error: unknown) =>
          kit.status(`The labels could not be read: ${reasonText(error)}`, "error"),
      ),
    );
  };

  /**
   * The actions the host and this viewer both allow, as menu entries for the state the
   * pull request is in now. Nothing is remembered: each open reads the pull request again,
   * so a change that failed shows as the choice it was.
   */
  const actionMenu = (
    entry: PullRequestListEntry,
    detail: PullRequestDetail,
    workspace: FeatureWorkspace,
  ) => {
    const can = (action: PullRequestAction) =>
      detail.viewerPermissions.actions.includes(action) &&
      detail.capabilities.actions.includes(action);
    const open = detail.state === "open";
    const options: Array<{ label: string; description: string; value: string }> = [];
    const offer = (action: PullRequestAction, label: string, description: string) =>
      options.push({ label, description, value: action });
    // A host that counts nothing (Azure DevOps) sends zeros; "0 files" would be untrue.
    const lines = detail.changedFiles > 0 ? `+${detail.additions} -${detail.deletions}` : "";
    if (detail.capabilities.diff) {
      options.push({
        label: "Read the changes",
        description: lines
          ? `${lines} in ${detail.changedFiles} file${detail.changedFiles === 1 ? "" : "s"}.`
          : "Its files, line by line.",
        value: "code",
      });
    }
    if (hasReviewThreads(detail)) {
      options.push({
        label: "Review threads…",
        description: "Read them, answer them, and resolve them.",
        value: "threads",
      });
    }
    if (open && can("merge")) offer("merge", "Merge…", "Choose how it is merged.");
    if (open && detail.isDraft && can("ready")) {
      offer("ready", "Mark ready for review", "It stops being a draft.");
    }
    if (open && !detail.isDraft && can("draft")) {
      offer("draft", "Return to draft", "Reviewers are no longer asked.");
    }
    if (open && can("update-branch") && (detail.behindBy ?? 0) > 0) {
      offer("update-branch", "Update the branch…", `It is ${detail.behindBy} behind its base.`);
    }
    if (open && can("enable-auto-merge") && detail.autoMergeEnabled !== true) {
      offer("enable-auto-merge", "Turn on auto-merge…", "The host merges it once it is ready.");
    }
    if (open && can("disable-auto-merge") && detail.autoMergeEnabled === true) {
      offer("disable-auto-merge", "Turn off auto-merge", "It will not be merged by itself.");
    }
    if (open && can("close")) offer("close", "Close", "Without merging.");
    if (detail.state === "closed" && can("reopen")) offer("reopen", "Reopen", "It is open again.");
    if (detail.state === "merged" && can("revert")) {
      offer("revert", "Revert…", "Opens a new pull request that reverses it.");
    }
    if (open && can("approve-workflows") && (detail.workflowApprovalsRequired ?? 0) > 0) {
      offer(
        "approve-workflows",
        "Approve workflows",
        `${detail.workflowApprovalsRequired} waiting for a maintainer.`,
      );
    }
    const edits = detail.maintainerEdits;
    if (open && edits && edits.allowed && can("stop-maintainer-edits")) {
      offer("stop-maintainer-edits", "Stop maintainers editing this branch", edits.notice);
    }
    if (open && edits && !edits.allowed && can("allow-maintainer-edits")) {
      offer("allow-maintainer-edits", "Let maintainers edit this branch", edits.notice);
    }
    // Whether the viewer may is the host's to say when asked: its refusal is shown as it words it.
    // The menu lists the host's candidates, so a host that takes a name instead offers none here.
    const reviewers = detail.capabilities.reviewers;
    if (open && reviewers?.request && reviewers.listCandidates) {
      options.push({
        label: "Ask for reviewers…",
        description: "Choose who is asked, or take a request back.",
        value: "reviewers",
      });
    }
    if (detail.capabilities.labels) {
      options.push({
        label: "Set labels…",
        description: "Put labels on, or take them off.",
        value: "labels",
      });
    }
    options.push({
      label: "Continue in a thread…",
      description: "Open one that works on it, or start a new one.",
      value: "threads-on-it",
    });
    const link = threads.linkOption(entry);
    if (link) options.push(link);
    const watch = open ? threads.watchOption(entry) : null;
    if (watch) options.push(watch);
    const state = stateOf(detail);
    kit.menu({
      title: `${sigil(entry.url)}${entry.number} ${printable(detail.title)}${state === "open" ? "" : ` · ${state}`}`,
      options,
      onChoose: (value) => {
        if (value === "watch") return watch?.run();
        if (value === "link") return link?.run();
        if (value === "threads-on-it") return threads.continueIn(entry, workspace);
        if (value === "code") {
          return kit.showDiff({
            label: [`${sigil(entry.url)}${entry.number}`, lines].filter(Boolean).join(" · "),
            load: () => client.pullRequestDiff(refOf(entry)),
          });
        }
        if (value === "threads") return reviewThreadsMenu(kit, entry, detail, reasonText);
        if (value === "reviewers") return reviewerMenu(entry);
        if (value === "labels") return labelMenu(entry);
        const action = value as PullRequestAction;
        // A merge or a workflow run is of the commit that was shown, never one pushed since.
        const seen = detail.headSha ? { expectedHeadSha: detail.headSha } : {};
        // A host that names no method for an action it offers uses its own default.
        if (action === "merge" || action === "enable-auto-merge") {
          const methods = (["merge", "squash", "rebase", "fast-forward"] as const).filter(
            (method) => detail.mergeCapabilities[method] === true,
          );
          if (methods.length === 0) return runPullRequestAction(entry, action, seen);
          kit.menu({
            title: action === "merge" ? "merge method" : "auto-merge method",
            options: methods.map((method) => ({ label: method, description: "", value: method })),
            onChoose: (method) =>
              runPullRequestAction(entry, action, {
                mergeMethod: method as PullRequestMergeMethod,
                ...seen,
              }),
          });
        } else if (action === "update-branch") {
          const methods = detail.viewerPermissions.updateMethods ?? [];
          if (methods.length === 0) return runPullRequestAction(entry, action);
          kit.menu({
            title: "update method",
            options: methods.map((method) => ({ label: method, description: "", value: method })),
            onChoose: (method) =>
              runPullRequestAction(entry, action, {
                updateMethod: method as PullRequestUpdateMethod,
              }),
          });
        } else if (action === "revert") {
          kit.menu({
            title: `Open a revert of ${sigil(entry.url)}${entry.number}?`,
            options: [
              { label: "Open the revert", description: "A new pull request.", value: "go" },
              { label: "Cancel", description: "", value: "no" },
            ],
            onChoose: (answer) => {
              if (answer === "go") runPullRequestAction(entry, action);
            },
          });
        } else {
          // The host's notice about secrets goes with either choice: it is what the setting is.
          const isEdits = action === "allow-maintainer-edits" || action === "stop-maintainer-edits";
          runPullRequestAction(
            entry,
            action,
            action === "approve-workflows" ? seen : {},
            isEdits ? edits?.notice : undefined,
          );
        }
      },
    });
  };

  const openPullRequest = (entry: PullRequestListEntry, workspace: FeatureWorkspace) => {
    const name = `${sigil(entry.url)}${entry.number}`;
    kit.status(`Reading ${name}…`, "busy");
    void kit.track(
      client.pullRequestDetail(refOf(entry)).then(
        (detail) => {
          // What is missing for want of a known permission is explained, not just absent.
          const why = detail.viewerPermissions.notice;
          kit.status(
            why ? `${name}: ${why}` : `${name} ${printable(detail.title)}`,
            why ? "warning" : "info",
          );
          actionMenu(entry, detail, workspace);
        },
        (error: unknown) => kit.status(`Could not read ${name}: ${reasonText(error)}`, "error"),
      ),
    );
  };
  const pullRequestActions = pullRequestList(kit, openPullRequest, reasonText);
  const threads = pullRequestThreads(kit, startThreadOn, reasonText);
  const news = pullRequestNews(kit, threads);
  const ofThread = threadPullRequests(kit, threads, news);

  // --- providers and publishing ------------------------------------------------

  // What the checkout's own machine has installed and is signed in to: it publishes from there.
  const discover = (workspace: FeatureWorkspace | null) =>
    client.discoverSourceControl(workspace ?? undefined);
  const unreadProviders = (error: unknown) =>
    kit.status(`Could not read providers: ${errorText(error)}`, "error");

  const showProviders = () => {
    void kit.track(
      discover(kit.workspace()).then(
        (found) =>
          kit.menu({
            title: "source control",
            options: [...found.versionControlSystems, ...found.sourceControlProviders].map(
              (item) => {
                const version = Option.getOrNull(item.version);
                const installed =
                  item.status === "available"
                    ? `installed${version ? ` ${version}` : ""}`
                    : `unavailable: ${item.installHint}`;
                const auth =
                  "auth" in item
                    ? item.auth.status === "authenticated"
                      ? ` · signed in${Option.isSome(item.auth.account) ? ` as ${item.auth.account.value}` : ""}`
                      : item.auth.status === "unauthenticated"
                        ? " · signed out"
                        : " · sign-in unknown"
                    : "";
                return { label: item.label, description: `${installed}${auth}`, value: item.kind };
              },
            ),
            onChoose: () => {},
          }),
        unreadProviders,
      ),
    );
  };

  const publish = () => {
    // Published by the machine that said who is signed in, whatever the cluster does meanwhile.
    const workspace = kit.workspace();
    if (!workspace) return;
    void kit.track(
      discover(workspace).then((found) => {
        const signedIn = found.sourceControlProviders.filter(
          (provider) => provider.status === "available" && provider.auth.status === "authenticated",
        );
        if (signedIn.length === 0) {
          kit.status("No source provider is signed in on the server.", "warning");
          return;
        }
        const askRepository = (provider: SourceControlProviderKind) =>
          kit.ask({
            label: "repository",
            placeholder: "owner/name",
            onSubmit: (repository) => {
              if (repository === "") return;
              kit.menu({
                title: `publish ${repository}`,
                options: [
                  {
                    label: "Private",
                    description: "Only you and people you invite.",
                    value: "private",
                  },
                  { label: "Public", description: "Anyone can see it.", value: "public" },
                ],
                onChoose: (visibility) =>
                  kit.menu({
                    title: "remote protocol",
                    options: [
                      {
                        label: "Automatic",
                        description: "What the provider's CLI is set up to use.",
                        value: "auto",
                      },
                      { label: "SSH", description: "git@host:owner/name.git", value: "ssh" },
                      {
                        label: "HTTPS",
                        description: "https://host/owner/name.git",
                        value: "https",
                      },
                    ],
                    onChoose: (protocol) =>
                      void report(
                        client.publishRepository(
                          {
                            cwd: workspace.cwd as never,
                            provider,
                            repository: repository as never,
                            visibility: visibility as never,
                            protocol: protocol as never,
                          },
                          workspace.projectId,
                        ),
                        (result) =>
                          `Published to ${result.repository.url}; ${result.remoteName} is ${result.remoteUrl}.`,
                        "Publish failed",
                      ),
                  }),
              });
            },
          });
        if (signedIn.length === 1) askRepository(signedIn[0]!.kind);
        else {
          kit.menu({
            title: "publish to",
            options: signedIn.map((provider) => ({ label: provider.label, value: provider.kind })),
            onChoose: (kind) => askRepository(kind as SourceControlProviderKind),
          });
        }
      }, unreadProviders),
    );
  };

  return {
    sync: () => {
      linked.sync();
      news.sync();
    },
    commands: () => {
      if (cwd() === null) return [];
      const repo = isRepo();
      const offered = kit.hostPluginOff() === null;
      return [
        ...(offered ? ofThread.commands() : []),
        ...(repo
          ? [
              {
                id: "repo.switch",
                title: "Switch or create a branch…",
                keywords: "ref checkout",
                action: "repo.switch",
              },
              { id: "repo.worktrees", title: "Worktrees…", action: "repo.worktrees" },
              ...(offered ? pullRequestCommands : []),
              {
                id: "repo.review",
                title: "Review changes against a base…",
                keywords: "diff compare branch whitespace",
                action: "repo.review",
              },
              {
                id: "repo.reviewWorkingTree",
                title: "Review uncommitted changes…",
                keywords: "diff working tree dirty untracked whitespace",
                action: "repo.reviewWorkingTree",
              },
              ...(offersCommits(kit)
                ? [
                    {
                      id: "repo.reviewCommit",
                      title: "Review one commit…",
                      keywords: "diff branch commits hash sha history log",
                      action: "repo.reviewCommit",
                    },
                  ]
                : []),
            ]
          : [
              {
                id: "repo.init",
                title: "Initialize a repository",
                keywords: "init version control",
                action: "repo.init",
              },
            ]),
        ...(repo && status()?.hasPrimaryRemote === false
          ? [
              {
                id: "repo.publish",
                title: "Publish repository…",
                keywords: "remote origin github create",
                action: "repo.publish",
              },
            ]
          : []),
        {
          id: "repo.providers",
          title: "Source-control providers",
          keywords: "github gitlab gh installed signed in",
          action: "repo.providers",
        },
      ];
    },
    dispatch: (action, payload) => {
      // The palette may have been open since before the plugin was turned off.
      const off = PULL_REQUEST_ACTIONS.has(action) ? kit.hostPluginOff() : null;
      if (off) {
        kit.status(hostPluginOffText(off), "info");
        return true;
      }
      switch (action) {
        case "repo.threadPullRequests": {
          const key = payloadField(payload, "key");
          ofThread.open(typeof key === "string" ? key : undefined);
          return true;
        }
        case "repo.review":
          review();
          return true;
        case "repo.reviewWorkingTree":
          reviewWorkingTree();
          return true;
        case "repo.reviewCommit":
          void kit.track(pickCommit(kit));
          return true;
        case "repo.switch":
          switchRef();
          return true;
        case "repo.worktrees":
          worktrees();
          return true;
        case "repo.pullRequest":
          checkOutPullRequest();
          return true;
        case "repo.pullRequestActions":
          pullRequestActions();
          return true;
        case "repo.init": {
          const where = cwd();
          if (where) {
            void report(
              client.initRepository(where),
              () => "Repository initialized.",
              "Could not initialize a repository",
            );
          }
          return true;
        }
        case "repo.providers":
          showProviders();
          return true;
        case "repo.publish":
          publish();
          return true;
        default:
          return false;
      }
    },
  };
}
