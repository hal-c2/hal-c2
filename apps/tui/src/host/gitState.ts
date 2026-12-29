import type { GitActionFailureCta, GitStackedAction, VcsStatusResult } from "@hal-c2/contracts";
import type { ShellGitState } from "@hal-c2/contracts/shell";

import {
  buildGitMenuItems,
  buildGitPanelActions,
  gitActionNeedsCommitMessage,
  hasSomethingToCommit,
  unchangedTreeText,
  resolveGitQuickAction,
  type GitPanelAction,
} from "../gitActions.logic.ts";
import { clip, clipMiddle } from "../format.ts";
import { gitElapsed, type GitLogLine, type GitProgress } from "../store.ts";
import { sigil } from "../linkNames.ts";

/** One row of the source-control panel's action list. */
export interface TuiGitAction {
  readonly id: string;
  readonly label: string;
  readonly primary: boolean;
  readonly disabled: boolean;
  readonly hint: string | null;
  /** `copy` is a failure's remedy command, put on the clipboard. */
  readonly kind: GitPanelAction["kind"] | "copy";
  /** The stacked action a `git` row runs. */
  readonly action: GitStackedAction | null;
  readonly url: string | null;
  /** The command a `copy` row copies. */
  readonly command: string | null;
  /** The label as the row draws it: " ↗" after a link, clipped to the panel. */
  readonly text: string;
}

/**
 * Published under `git`: the contract's git control model plus what the
 * terminal's source-control panel draws (summary lines, the keyboard-navigable
 * action list, the pending commit message prompt).
 */
export interface TuiGitState extends Omit<ShellGitState, "progress"> {
  /** The branch as the "on …" row draws it, clipped to the panel. */
  readonly branchText: string;
  readonly actions: ReadonlyArray<TuiGitAction>;
  readonly selectedIndex: number;
  /** The highlighted action's hint (why it is disabled, or how it opens), whole: the panel wraps it. */
  readonly selectedHint: string | null;
  /**
   * "↑2 ↓1 origin/main" or "up to date with main", the upstream's name losing its middle to
   * fit the panel; the word "upstream" when the MC names none, and "" without an upstream.
   */
  readonly syncLine: string;
  /** "◰ PR #12 " (GitLab: "!12") in the state's colour, then "open ↗" dimmed; "" without a PR. */
  readonly prLabel: string;
  readonly prStateLabel: string;
  readonly prState: string | null;
  readonly prUrl: string | null;
  /** "3 files · +10 -2", or "working tree clean". */
  readonly changesLine: string;
  /**
   * Set while the panel asks for a commit message for this action. `seq` counts the
   * prompts, `message` is what each starts with (a failed commit's), and `hint` is the box's line of keys, with how many files will be committed.
   */
  readonly commitPrompt: {
    readonly action: GitStackedAction;
    readonly label: string;
    readonly seq: number;
    readonly message: string;
    readonly hint: string;
  } | null;
  /** The running (or last) action's phases, hooks and hook output, clipped to the panel. */
  readonly log: ReadonlyArray<{ readonly kind: GitLogLine["kind"]; readonly text: string }>;
  /** The last action failed: its error stays in `log` until dismissed. */
  readonly failed: boolean;
  /**
   * The running action's stage ("Committing...") and how long it has run ("7s"); null when
   * idle. A hook's output is listed in `log`, not on a `hookLine` as the contract's has it.
   */
  readonly progress: { readonly stage: string; readonly elapsed: string } | null;
}

export function buildTuiGitState(input: {
  readonly status: VcsStatusResult | null;
  readonly busy: boolean;
  readonly selectedIndex: number;
  /** False where the plugin that serves the checkout's host is off: no pull request shows. */
  readonly pullRequests?: boolean;
  readonly commitPrompt: TuiGitState["commitPrompt"];
  /** The panel's width; RightPanel clips its rows to the room inside border and padding. */
  readonly width: number;
  readonly log?: ReadonlyArray<GitLogLine>;
  readonly progress?: GitProgress | null;
  /** What the MC offers to fix the last failure: listed first until the log is dismissed. */
  readonly remedy?: GitActionFailureCta | null;
}): TuiGitState {
  const { status, busy, pullRequests = true } = input;
  const room = Math.max(6, input.width - 4);
  const quick = resolveGitQuickAction(status, busy, pullRequests);
  const remedy = input.remedy ? [remedyAction(input.remedy, room)] : [];
  const actions = remedy.concat(
    buildGitPanelActions(status, busy, pullRequests).map((action): TuiGitAction => ({
      id: action.id,
      label: action.label,
      primary: action.primary,
      disabled: action.disabled,
      hint: action.hint ?? null,
      kind: action.kind,
      action: action.kind === "git" ? action.action : null,
      url: action.kind === "url" ? action.url : null,
      command: null,
      text: clip(`${action.label}${action.kind === "url" ? " ↗" : ""}`, room - 2),
    })),
  );
  const selectedIndex = clampIndex(input.selectedIndex, actions.length);
  const menuItems = buildGitMenuItems(status, busy, pullRequests);
  const pr = (pullRequests && status?.pr) || null;
  const fileCount = status?.workingTree.files.length ?? 0;
  return {
    available: status !== null,
    isRepo: status?.isRepo ?? false,
    busy,
    initPending: false,
    quickAction: {
      label: quick.label,
      disabledReason: quick.kind === "show_hint" ? quick.hint : null,
      kind: quick.kind,
    },
    menu: menuItems.map((item) => ({
      id: item.id,
      label: item.label,
      disabledReason: item.disabled
        ? (actions.find((action) => action.id === `menu-${item.id}`)?.hint ?? null)
        : null,
    })),
    // Publishing needs the provider flow, which the terminal does not have.
    canPublish: false,
    hints: [],
    branch: status?.refName ?? null,
    isDefaultRef: status?.isDefaultRef ?? false,
    // The contract's commit-dialog list; the panel itself shows only the count.
    files: (status?.workingTree.files ?? []).map(({ path, insertions, deletions }) => ({
      path,
      insertions,
      deletions,
    })),
    branchText: clip(status?.refName ?? "(detached)", room),
    pendingDefaultBranch: null,
    actions,
    selectedIndex,
    selectedHint: actions[selectedIndex]?.hint ?? null,
    syncLine: status ? syncLine(status, room) : "",
    prLabel: pr ? `◰ PR ${sigil(pr.url)}${pr.number} ` : "",
    prStateLabel: pr ? `${pr.state} ↗` : "",
    prState: pr?.state ?? null,
    prUrl: pr?.url ?? null,
    changesLine: !status
      ? ""
      : status.hasWorkingTreeChanges
        ? clip(
            `${fileCount} ${fileCount === 1 ? "file" : "files"} · +${status.workingTree.insertions} -${status.workingTree.deletions}`,
            room,
          )
        : clip(unchangedTreeText(status, "working tree clean"), room),
    commitPrompt: input.commitPrompt,
    // The newest lines that fit a short pane; an error is always the last and stays.
    // An error's reason is the part to read, so it is not clipped: the panel wraps it.
    log: (input.log ?? []).slice(-8).map((line) => {
      const text = `${line.kind === "phase" ? "▸ " : line.kind === "error" ? "✗ " : line.kind === "hook" ? "⚙ " : "  "}${line.text}`;
      return { kind: line.kind, text: line.kind === "error" ? text : clip(text, room) };
    }),
    failed: (input.log ?? []).some((line) => line.kind === "error"),
    progress: input.progress
      ? { stage: input.progress.stage, elapsed: gitElapsed(input.progress.elapsedMs) }
      : null,
  };
}

function remedyAction(remedy: GitActionFailureCta, room: number): TuiGitAction {
  const opens = remedy.kind === "open_url";
  return {
    id: "remedy",
    label: remedy.label,
    primary: false,
    disabled: false,
    hint: opens
      ? "Ctrl-click the link, or press Enter to copy it."
      : `Press Enter to copy \`${remedy.command}\`.`,
    kind: opens ? "url" : "copy",
    action: null,
    url: opens ? remedy.url : null,
    command: opens ? null : remedy.command,
    text: clip(`${remedy.label}${opens ? " ↗" : ""}`, room - 2),
  };
}

function syncLine(status: VcsStatusResult, room: number): string {
  const { aheadCount: ahead, behindCount: behind, upstreamRef } = status;
  if (ahead === 0 && behind === 0 && !status.hasUpstream) return "";
  const counts = [ahead > 0 ? `↑${ahead}` : "", behind > 0 ? `↓${behind}` : ""];
  const lead = ahead > 0 || behind > 0 ? counts.filter(Boolean).join(" ") : "up to date with";
  const nameRoom = Math.max(MIN_UPSTREAM_COLUMNS, room - Bun.stringWidth(lead) - 1);
  return `${lead} ${upstreamRef === undefined ? "upstream" : clipMiddle(upstreamRef, nameRoom)}`;
}

export function clampIndex(index: number, length: number): number {
  if (length <= 0) return 0;
  return Math.min(Math.max(0, index), length - 1);
}

/** The least a shortened upstream name is drawn in: as wide as the word it stands in for. */
const MIN_UPSTREAM_COLUMNS = "upstream".length;

/** What running a stacked action from the panel does, given the checkout. */
export type GitRunPlan =
  | { readonly kind: "run"; readonly action: GitStackedAction }
  | { readonly kind: "prompt"; readonly action: GitStackedAction }
  | { readonly kind: "nothing"; readonly message: string };

/**
 * A commit-bearing action on a clean tree skips the commit (commit & push just
 * pushes, commit/push/PR just opens the PR); a bare commit has nothing to do.
 * Otherwise a commit asks for its message first.
 */
export function planGitRun(action: GitStackedAction, status: VcsStatusResult | null): GitRunPlan {
  if (!gitActionNeedsCommitMessage(action)) return { kind: "run", action };
  if (status && !hasSomethingToCommit(status)) {
    if (action === "commit_push") return { kind: "run", action: "push" };
    if (action === "commit_push_pr") return { kind: "run", action: "create_pr" };
    return { kind: "nothing", message: "Nothing to commit." };
  }
  return { kind: "prompt", action };
}
