import * as NodeUtil from "node:util";

import type { GitStackedAction } from "@hal-c2/contracts";
import type { PropertyMap } from "opentui-qml";

import { clipMiddle } from "../format.ts";
import { fitHint } from "../keymap.ts";
import type { Store, StoreState } from "../store.ts";
import type { PickRequest, PickUpdate } from "./composerState.ts";
import { featureBranchUnavailableReason } from "../gitActions.logic.ts";
import { buildTuiGitState, clampIndex, planGitRun, type TuiGitState } from "./gitState.ts";
import type { TuiMode } from "./layoutState.ts";

/** The `layout.rightPanel.kind` of the source-control panel. */
export const SOURCE_CONTROL_PANEL = "sourceControl";

const payloadField = (payload: unknown, field: string): unknown =>
  typeof payload === "object" && payload !== null
    ? (payload as Record<string, unknown>)[field]
    : undefined;

/** Said instead of running a commit that every changed file was left out of. */
const NOTHING_CHOSEN = "Every file is left out.";

/** A file name is the repository's, and untrusted: only its printable text reaches the terminal. */
const printable = (path: string) =>
  // eslint-disable-next-line no-control-regex
  NodeUtil.stripVTControlCharacters(path).replace(/[\u0000-\u001f\u007f-\u009f]/g, "");

/**
 * The source-control panel's git state and actions (`git.*`). The host owns
 * the panel slot (`layout.rightPanel`), forwards store changes (`publish`),
 * panel open/close (`panelChanged`) and unhandled actions (`dispatch`) here.
 */
export function createSourceControl(deps: {
  readonly store: Store;
  readonly state: PropertyMap;
  readonly setMode: (mode: TuiMode) => void;
  readonly mode: () => TuiMode;
  /** Whether the source-control panel is open and has the keys. */
  readonly panel: () => { readonly open: boolean; readonly focused: boolean };
  /** The panel's width in cells. */
  readonly width: () => number;
  /** Open the source-control panel with the keys on it. */
  readonly focusPanel: () => void;
  /** Ask the user to choose (the picker). */
  readonly menu: (spec: PickRequest) => PickUpdate;
  /** Close the picker when it is the one with this title. */
  readonly closeMenu: (title: string) => void;
  /** The cells a line in the composer's box has. */
  readonly composerWidth: () => number;
  /** How the commit prompt's chord for `action` reads; null when the user unbound it. */
  readonly commitKey: (action: string) => string | null;
  /** The plugin that serves the checkout's host is off: the panel offers no pull request. */
  readonly pullRequestsOff: () => boolean;
  /** Put text on the system clipboard; false when the terminal cannot (OSC 52). */
  readonly copyToClipboard?: ((text: string) => boolean) | undefined;
}) {
  const { store, state } = deps;
  let gitIndex = 0;
  let commitPrompt: Pick<NonNullable<TuiGitState["commitPrompt"]>, "action" | "label"> | null =
    null;
  /** Counts the prompts, so each one starts with its own message. */
  let promptSeq = 0;
  /** What was written for a commit that did not happen, by thread or project: its next prompt starts with it. */
  const notCommitted = new Map<string, string>();
  const where = () => {
    const { selection } = store.getState();
    return `${selection?.kind}:${selection?.id}`;
  };
  /**
   * Paths the user left out of the commit being asked about. What is left out stays out
   * while the list of changes moves; a new file is in.
   */
  let excluded = new Set<string>();
  /** The file picker's title while it may be open, and how to refresh it. */
  let filesMenu: { title: string; update: PickUpdate } | null = null;
  /** The user chose a new branch for the action the commit prompt is asking about. */
  let featureBranch = false;

  const current = () => store.getState();

  const changedFiles = () => current().vcsStatus?.workingTree.files ?? [];
  /**
   * What was left out that keeps `file` out: the file under its name or the one it was
   * renamed from, or, as the MC lists a folder of very many new files as one row
   * (`new/`), the folder it is in or a file in it.
   */
  const keptOutBy = (file: ReturnType<typeof changedFiles>[number]) =>
    [...excluded].filter((out) =>
      [file.path, file.previousPath].some(
        (name) =>
          name !== undefined &&
          (name === out ||
            (out.endsWith("/") && name.startsWith(out)) ||
            (name.endsWith("/") && out.startsWith(name))),
      ),
    );
  const isLeftOut = (file: Parameters<typeof keptOutBy>[0]) => keptOutBy(file).length > 0;
  const chosenFiles = () => changedFiles().filter((file) => !isLeftOut(file));
  /** Take a listed file out, or put it back and leave the others as they are. */
  const toggleFile = (path: string) => {
    const file = changedFiles().find((candidate) => candidate.path === path);
    if (!file) return;
    const keeping = keptOutBy(file);
    if (keeping.length === 0) {
      excluded.add(path);
      return;
    }
    const others = changedFiles().filter((other) => other !== file && isLeftOut(other));
    for (const out of keeping) excluded.delete(out);
    for (const other of others) excluded.add(other.path);
  };

  const commitPromptState = (): TuiGitState["commitPrompt"] => {
    if (!commitPrompt) return null;
    const total = changedFiles().length;
    const chord = deps.commitKey("git.commit.files");
    const files = `files: ${chosenFiles().length} of ${total}`;
    const hint = fitHint(
      [
        { text: "Enter commit", rank: 2 },
        ...(total > 0 ? [{ text: chord ? `${chord} ${files}` : files, rank: 1 }] : []),
        { text: "Esc cancel", rank: 0 },
      ],
      deps.composerWidth(),
    );
    return { ...commitPrompt, seq: promptSeq, message: notCommitted.get(where()) ?? "", hint };
  };

  const gitState = () =>
    buildTuiGitState({
      pullRequests: !deps.pullRequestsOff(),
      status: current().vcsStatus,
      busy: current().gitBusy,
      selectedIndex: gitIndex,
      commitPrompt: commitPromptState(),
      width: deps.width(),
      log: current().gitLog,
      progress: current().gitProgress,
      remedy: current().gitRemedy,
    });
  let publishedOff = false;
  const publishGit = () => {
    publishedOff = deps.pullRequestsOff();
    const next = gitState();
    gitIndex = next.selectedIndex;
    state.set("git", next);
  };

  const runGit = (action: GitStackedAction, label: string) => {
    const status = current().vcsStatus;
    const plan = planGitRun(action, status);
    if (plan.kind === "nothing") {
      store.setStatus(plan.message);
      return;
    }
    const start = (onNewBranch: boolean) => {
      if (plan.kind === "run") {
        store.runGitAction(plan.action, undefined, { featureBranch: onNewBranch });
        return;
      }
      // The message is asked for in the panel, which opens for it if needed.
      dropPrompt();
      featureBranch = onNewBranch;
      promptSeq += 1;
      commitPrompt = { action: plan.action, label };
      publishGit();
      deps.focusPanel();
    };
    // Nothing reaches the default branch (or a pull request from it) unasked.
    if (!status?.isDefaultRef || plan.action === "commit") {
      start(false);
      return;
    }
    const branch = status.refName ?? "the default branch";
    const featureBranchOff = featureBranchUnavailableReason({
      action: plan.action,
      branchName: branch,
      hasWorkingTreeChanges: status.hasWorkingTreeChanges,
      mergeInProgress: status.mergeInProgress,
    });
    deps.menu({
      title: `${label} on the default branch ${branch}?`,
      returnMode: deps.panel().focused ? "panel" : "compose",
      options: [
        {
          label: `Continue on ${branch}`,
          description: `${label} lands on ${branch}.`,
          value: "continue",
        },
        {
          label: "Create a feature branch and continue",
          description: featureBranchOff ?? `The same action, on a new branch off ${branch}.`,
          value: "branch",
          disabled: featureBranchOff !== null,
        },
        { label: "Cancel", description: "Nothing is committed or pushed.", value: "cancel" },
      ],
      index: 2,
      onChoose: (choice) => {
        if (choice === "cancel" || (choice === "branch" && featureBranchOff !== null)) return;
        start(choice === "branch");
      },
    });
  };

  const copyPrUrl = (url: string) => {
    const copied = deps.copyToClipboard?.(url) ?? false;
    store.setStatus(
      copied ? "PR link copied. Ctrl-click the underlined link to open it." : `Open PR: ${url}`,
      copied ? "success" : "info",
    );
  };

  /** A failure's remedy to the clipboard, or shown whole where the terminal has none. */
  const copyRemedy = (text: string, what: "Link" | "Command") => {
    const copied = deps.copyToClipboard?.(text) ?? false;
    store.setStatus(
      copied ? `${what} copied: ${text}` : `${what === "Link" ? "Open" : "Run"}: ${text}`,
      copied ? "success" : "info",
    );
  };

  const activate = (index: number) => {
    const action = gitState().actions[index];
    if (!action) return;
    if (action.disabled) {
      if (action.hint) store.setStatus(action.hint, "info");
      return;
    }
    if (action.kind === "url" && action.url) {
      if (action.id === "remedy") copyRemedy(action.url, "Link");
      else copyPrUrl(action.url);
      return;
    }
    if (action.kind === "copy" && action.command) {
      copyRemedy(action.command, "Command");
      return;
    }
    if (action.kind === "pull") {
      store.pullGit();
      return;
    }
    if (action.kind === "git" && action.action) runGit(action.action, action.label);
  };

  /** The file picker's rows; each is chosen to take its file out or put it back. */
  const fileMenu = () => {
    const files = changedFiles();
    // SelectOverlay gives a label all but 6 cells of the row, and the box takes 4 of them.
    const room = deps.composerWidth() - 10;
    return {
      title: `Commit ${chosenFiles().length} of ${files.length} files`,
      status: files.length > 0 ? ("ready" as const) : ("empty" as const),
      options: files.map((file) => {
        const counts = `  +${file.insertions} -${file.deletions}`;
        const path = clipMiddle(printable(file.path), room - counts.length);
        return { label: `${isLeftOut(file) ? "[ ]" : "[x]"} ${path}${counts}`, value: file.path };
      }),
    };
  };

  const openFiles = (index = 0) => {
    const menu = fileMenu();
    const update = deps.menu({
      ...menu,
      index,
      returnMode: "commit",
      verbs: { enter: "toggle", escape: "done" },
      onChoose: (path) => {
        toggleFile(path);
        publishGit();
        // The picker closed on the choice; it opens again on the same row.
        openFiles(changedFiles().findIndex((file) => file.path === path));
      },
    });
    filesMenu = { title: menu.title, update };
  };

  const refreshFiles = () => {
    if (!filesMenu) return;
    const menu = fileMenu();
    filesMenu.update(menu);
    filesMenu = { ...filesMenu, title: menu.title };
  };

  /** Forget the prompt and what was left out of it: a choice holds for one commit. */
  const dropPrompt = () => {
    if (filesMenu) deps.closeMenu(filesMenu.title);
    filesMenu = null;
    excluded = new Set();
    commitPrompt = null;
    featureBranch = false;
  };

  const endCommitPrompt = () => {
    dropPrompt();
    publishGit();
    deps.setMode(deps.panel().focused ? "panel" : "compose");
  };

  const dispatch = (action: string, payload?: unknown): boolean => {
    switch (action) {
      case "git.next":
      case "git.previous": {
        const count = gitState().actions.length;
        if (count === 0) return true;
        gitIndex = (gitIndex + (action === "git.next" ? 1 : count - 1)) % count;
        publishGit();
        return true;
      }
      case "git.select": {
        const index = payloadField(payload, "index");
        if (typeof index === "number") {
          gitIndex = clampIndex(index, gitState().actions.length);
          publishGit();
        }
        return true;
      }
      case "git.activate": {
        const index = payloadField(payload, "index");
        if (typeof index === "number") gitIndex = clampIndex(index, gitState().actions.length);
        activate(gitIndex);
        return true;
      }
      case "git.run": {
        const stacked = payloadField(payload, "action");
        const label = payloadField(payload, "label");
        if (typeof stacked === "string") {
          runGit(stacked as GitStackedAction, typeof label === "string" ? label : stacked);
        }
        return true;
      }
      case "git.pull":
        store.pullGit();
        return true;
      case "git.openPr": {
        const url = gitState().prUrl;
        if (url) copyPrUrl(url);
        return true;
      }
      case "git.commit":
      // Tab in the commit prompt: the server's writer model writes the message.
      case "git.commit.generate": {
        const generate = action === "git.commit.generate";
        if (!commitPrompt) return !generate;
        const chosen = chosenFiles();
        if (chosen.length === 0 && changedFiles().length > 0) {
          store.setStatus(NOTHING_CHOSEN, "warning");
          return true;
        }
        const message = payloadField(payload, "message");
        const text = typeof message === "string" ? message.trim() : "";
        // With nothing left out, the call names no file: the MC commits the tree as it is
        // then. What was left out may be off the list now and change again before that.
        const filePaths =
          excluded.size > 0 && chosen.length > 0 ? chosen.map((file) => file.path) : undefined;
        const asked = where();
        const onNotCommitted = () => void notCommitted.set(asked, text);
        notCommitted.delete(asked);
        // An empty message keeps the prompt open; the store says why.
        store.runGitAction(commitPrompt.action, generate ? undefined : text, {
          ...(generate ? { generateMessage: true } : {}),
          featureBranch,
          ...(filePaths ? { filePaths } : {}),
          ...(text ? { onNotCommitted } : {}),
        });
        if (generate || text.length > 0) endCommitPrompt();
        return true;
      }
      case "git.commit.files":
        if (!commitPrompt) return false;
        if (changedFiles().length === 0) store.setStatus("No changed files to choose from.");
        else openFiles();
        return true;
      case "git.commit.cancel":
        endCommitPrompt();
        return true;
      case "git.log.dismiss":
        // Declined with nothing to dismiss, so the key reaches whatever is under it.
        if (current().gitLog.length === 0) return false;
        store.dismissGitLog();
        return true;
      default:
        return false;
    }
  };

  const publish = (prev: StoreState | null, next: StoreState) => {
    // Another thread or project has other changes: the prompt and its choice go.
    if (
      commitPrompt &&
      prev &&
      (prev.selection?.kind !== next.selection?.kind || prev.selection?.id !== next.selection?.id)
    ) {
      dropPrompt();
      publishGit();
      // Only the prompt's keys are handed back: whatever switched may hold them by now.
      if (deps.mode() === "commit") deps.setMode(deps.panel().focused ? "panel" : "compose");
    }
    // The remedy row sits first: a failure that offers one highlights it, and
    // when it goes the highlight stays on the action it was on.
    const hadRemedy = Boolean(prev?.gitRemedy);
    if (!hadRemedy && next.gitRemedy) gitIndex = 0;
    else if (hadRemedy && !next.gitRemedy) gitIndex = Math.max(0, gitIndex - 1);
    if (
      !prev ||
      prev.vcsStatus !== next.vcsStatus ||
      prev.gitBusy !== next.gitBusy ||
      prev.gitProgress !== next.gitProgress ||
      prev.gitLog !== next.gitLog ||
      prev.gitRemedy !== next.gitRemedy ||
      publishedOff !== deps.pullRequestsOff()
    ) {
      publishGit();
      if (prev && prev.vcsStatus !== next.vcsStatus) refreshFiles();
    }
  };

  let publishedWidth = "";
  return {
    dispatch,
    publish,
    /** The panel was resized: its rows clip to the new width. */
    resize: () => {
      const widths = `${deps.width()} ${deps.composerWidth()}`;
      if (widths === publishedWidth) return;
      publishedWidth = widths;
      publishGit();
    },
    /** The panel opened (highlight the first action) or closed (drop a pending commit message). */
    panelChanged: (open: boolean) => {
      if (open) gitIndex = 0;
      else dropPrompt();
      publishGit();
    },
    /** The mode a focused panel takes: the commit message while one is asked for. */
    focusMode: (): TuiMode => (commitPrompt ? "commit" : "panel"),
  };
}
