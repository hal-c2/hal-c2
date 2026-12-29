import type { ProjectId, ReviewCommit } from "@hal-c2/contracts";

import { mayNameCommit } from "../../commitLinks.ts";
import { printable } from "../../controlCharacters.ts";
import { clip } from "../../format.ts";
import { sigil } from "../../linkNames.ts";
import { shellSummary, type StoreState } from "../../store.ts";
import { relativeTime } from "../../theme.ts";
import type { TuiPageState } from "../host.ts";
import type { TuiMode } from "../layoutState.ts";
import type { MachineFacts } from "../machineFacts.ts";
import { threadMachineId } from "../projectCheckouts.ts";
import type { DiffReview } from "../threadView.ts";
import { errorText, type FeatureKit, type FeatureWorkspace } from "./kit.ts";

/** How long the MC has to say what a link is of. */
const LOOK_MS = 10_000;
const SUBJECT_CELLS = 48;
const WORKING_TREE = "__working-tree__";
const BASE = "__base__";

/** Whether the MC a project is on can show one commit (`capabilities.commitDiffs`). */
export function showsCommits(
  facts: MachineFacts,
  shell: StoreState["shell"],
  projectId: string | null,
): boolean {
  if (projectId === null) return false;
  const machine = facts.machine(threadMachineId(shell, { projectId }));
  return machine !== null && facts.can(machine, "commitDiffs");
}

export const offersCommits = (kit: FeatureKit): boolean =>
  showsCommits(kit.facts, kit.store.getState().shell, kit.workspace()?.projectId ?? null);

const shownDiff = (kit: FeatureKit) =>
  kit.state.get("diff") as { readonly open: boolean; readonly title: string };

/** Where the keys go when a choice of what to review is left: to the diff it was made over. */
export const behindReviewMenu = (kit: FeatureKit): TuiMode =>
  shownDiff(kit).open ? "diff" : "compose";

/** What the user is looking at: an answer that finds it changed comes too late to replace it. */
function lookingAt(kit: FeatureKit): string {
  const { selection } = kit.store.getState();
  const page = kit.state.get("page") as TuiPageState;
  const diff = shownDiff(kit);
  return JSON.stringify([
    selection?.kind,
    selection?.id,
    kit.workspace()?.cwd,
    page.kind === "draft" ? page.draftId : page.kind,
    diff.open ? diff.title : null,
    kit.mode(),
  ]);
}

/** A commit in the diff viewer; `held` is what was already read of it, for the first look. */
function commitReview(
  kit: FeatureKit,
  { cwd, projectId }: FeatureWorkspace,
  commit: ReviewCommit,
  ignoreWhitespace: boolean,
  held: Awaited<ReturnType<DiffReview["load"]>> | null = null,
): DiffReview {
  let first = held;
  return {
    label: [
      `commit ${commit.sha.slice(0, 8)}`,
      clip(printable(commit.subject), SUBJECT_CELLS),
      ignoreWhitespace ? "no whitespace" : "",
    ]
      .filter(Boolean)
      .join(" · "),
    load: async () => {
      const read = first;
      first = null;
      return (
        read ?? (await kit.client.commitDiff(cwd, commit.sha, ignoreWhitespace, projectId)).diff
      );
    },
  };
}

/** The branch's commits to pick one from, and the ways to the diffs of more than one. */
export async function pickCommit(kit: FeatureKit): Promise<void> {
  const workspace = kit.workspace();
  if (!workspace) return;
  if (!offersCommits(kit)) {
    kit.status("The HAL-C2 server of this thread cannot show one commit: update it.", "info");
    return;
  }
  const from = lookingAt(kit);
  const listed = await kit.client
    .branchCommits(workspace.cwd, workspace.projectId)
    .catch(errorText);
  if (lookingAt(kit) !== from) return;
  if (typeof listed === "string") {
    kit.status(`Could not list the commits: ${listed}`, "error");
    return;
  }
  const { commits, baseRef, truncated } = listed;
  const others = [
    { label: "Uncommitted changes…", description: "The working tree.", value: WORKING_TREE },
    { label: "Changes against a base…", description: "Every commit together.", value: BASE },
  ];
  const since = baseRef === null ? "" : ` since ${printable(baseRef)}`;
  const returnMode = behindReviewMenu(kit);
  kit.menu({
    title:
      commits.length === 0
        ? `review · no commits${since}`
        : `review a commit${since}${truncated ? ` · the newest ${commits.length}` : ""}`,
    searchable: true,
    returnMode,
    index: commits.length > 0 ? others.length : 0,
    options: [
      ...others,
      ...commits.map((commit) => ({
        label: `${commit.sha.slice(0, 8)} ${printable(commit.subject)}`,
        description: `${printable(commit.authorName)} · ${relativeTime(commit.committedAt, kit.nowMs())}`,
        value: commit.sha as string,
      })),
    ],
    onChoose: (value) => {
      if (value === WORKING_TREE) return void kit.dispatch("repo.reviewWorkingTree");
      if (value === BASE) return void kit.dispatch("repo.review");
      const commit = commits.find(({ sha }) => sha === value);
      if (!commit) return;
      kit.menu({
        title: `commit ${commit.sha.slice(0, 8)}`,
        returnMode,
        options: [
          { label: "Every change", description: "Whitespace included.", value: "all" },
          {
            label: "Ignore whitespace",
            description: "Leave out lines that differ only in spacing.",
            value: "ignore",
          },
        ],
        onChoose: (mode) => kit.showDiff(commitReview(kit, workspace, commit, mode === "ignore")),
      });
    },
  });
}

/**
 * Opens links to commits of the thread's repository in the diff viewer. The MC says what a link
 * is of; one it cannot show goes to `elsewhere`, where any other link does, with the MC's reason.
 * Nothing opens once the user looks at something else, or followed another link.
 */
export function createCommitLinks(
  kit: FeatureKit,
  elsewhere: (url: string, reason?: string) => void,
) {
  let looking: { readonly from: string; readonly said: string; readonly end: () => void } | null =
    null;
  const leave = () => {
    const said = looking?.said;
    looking?.end();
    const { shell, status, projectScopeIds } = kit.store.getState();
    if (said !== undefined && status === said)
      kit.status(shell ? shellSummary(shell, projectScopeIds) : "");
  };

  const look = async (url: string, workspace: FeatureWorkspace) => {
    const { cwd, projectId } = workspace;
    const cancel = kit.after(LOOK_MS, () => {
      if (looking !== mine) return;
      if (lookingAt(kit) !== mine.from) return leave();
      mine.end();
      elsewhere(url, "No answer about that commit.");
    });
    const mine = {
      from: lookingAt(kit),
      said: "Looking for the commit…",
      end: () => {
        cancel();
        looking = null;
      },
    };
    looking = mine;
    kit.status(mine.said, "busy");
    /** Whether the answer that just came is still wanted. */
    const wanted = () => {
      if (looking !== mine) return false;
      if (lookingAt(kit) === mine.from) return true;
      leave();
      return false;
    };
    try {
      const link = await kit.client.commitLink(cwd, url, projectId);
      if (!wanted()) return;
      if (link?.pullRequestNumber !== undefined) {
        const slash = link.repository.indexOf("/");
        const number = link.pullRequestNumber;
        leave();
        return kit.showDiff({
          label: `${sigil(url)}${number} · commit ${link.sha.slice(0, 8)}`,
          load: () =>
            kit.client.pullRequestDiff({
              projectId: projectId as ProjectId,
              host: link.repository.slice(0, slash),
              repository: link.repository.slice(slash + 1),
              number,
              commit: link.sha,
            }),
        });
      }
      const read = link && (await kit.client.commitDiff(cwd, link.sha, false, projectId));
      if (!wanted()) return;
      leave();
      if (read) kit.showDiff(commitReview(kit, workspace, read.commit, false, read.diff));
      else elsewhere(url);
    } catch (error) {
      if (!wanted()) return;
      leave();
      elsewhere(url, errorText(error));
    }
  };

  return {
    /** False for a link that is not worth asking about, or with no MC to ask. */
    follow: (url: string): boolean => {
      const workspace = kit.workspace();
      if (!workspace || !mayNameCommit(url) || !offersCommits(kit) || kit.offline()) return false;
      leave();
      void kit.track(look(url, workspace));
      return true;
    },
    leave,
    sync: () => {
      if (looking && lookingAt(kit) !== looking.from) leave();
    },
  };
}
