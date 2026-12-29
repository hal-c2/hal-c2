import type { PropertyMap } from "opentui-qml";

import { filterCommands, type Command } from "../commands.ts";
import { clip } from "../format.ts";
import { THEME } from "../theme.ts";
import type { TuiMode } from "./layoutState.ts";
import { chunk, styled, type StyledText } from "./styledText.ts";
import type { GoalControls } from "../goal.ts";
import {
  CLEAR_GOAL,
  DEFAULT_KEY_NAMES,
  keyed,
  type KeyNameOf,
  RESUME_GOAL,
  SEND_AND_START_NEW,
} from "../keymap.ts";
import type { ProjectPinning } from "./projectCheckouts.ts";
import { idFromKey } from "./sidebarState.ts";

// The command palette (^K): a query over the commands the current context
// offers. Each command is a host action, so running one is the same as
// pressing its chord; the palette closes before the action runs so an action
// that opens another overlay (a picker, settings) is not closed again.

/** A palette entry: a title and the host action it dispatches. */
export interface PaletteCommand {
  readonly id: string;
  readonly title: string;
  readonly hint?: string;
  /** The keymap action whose key, bound now, is the command's hint. */
  readonly keyOf?: string;
  readonly keywords?: string;
  readonly action: string;
  readonly payload?: unknown;
  /**
   * What the command leads to a choice of. The search suggests them by name
   * ("Change theme: Dracula"), and the action `palette.submenu` lists them here.
   */
  readonly options?: () => ReadonlyArray<PaletteOption>;
}

/** One choice of a command with `options`. */
export interface PaletteOption {
  readonly title: string;
  readonly hint?: string;
  readonly action: string;
  readonly payload?: unknown;
}

/** Published under `palette`. */
export interface TuiPaletteState {
  readonly open: boolean;
  readonly query: string;
  /** The title of the submenu shown; empty at the root. */
  readonly submenu: string;
  /** The keys, for the last row. */
  readonly hint: string;
  readonly commands: ReadonlyArray<{
    readonly id: string;
    readonly title: string;
    readonly hint: string;
    /** The host action the entry dispatches. */
    readonly action: string;
  }>;
  readonly index: number;
  /**
   * The commands in view, as CommandPalette draws them: a window around the
   * highlighted one, each row marked, clipped and followed by its shortcut.
   */
  readonly rows: ReadonlyArray<{
    readonly index: number;
    readonly active: boolean;
    readonly text: StyledText;
  }>;
}

export interface PaletteContext {
  /** A new-thread draft is open (workspace and branch pickers apply). */
  readonly newDraft: boolean;
  /** A new-thread draft that is not the open one waits in the thread list. */
  readonly waitingDraft: boolean;
  /** A Space page has the prompt (the ask's project and block kind pickers apply). */
  readonly page: boolean;
  readonly workspaceMode: "current" | "new-worktree" | null;
  /** The selected thread, when replying to one. */
  readonly threadId: string | null;
  readonly interactionMode: "default" | "plan";
  readonly hasProposedPlan: boolean;
  /** A Stop held the selected thread's queue. */
  readonly queueHeld: boolean;
  /** The selected thread has a turn running. */
  readonly running: boolean;
  /** There is a turn to stop: what the footer's Stop button goes by. */
  readonly stoppable: boolean;
  /** The subagent's thread that waits on the user, when one of the selected thread's does. */
  readonly childRequestKey?: string | null | undefined;
  /** A queued message is open for editing in the prompt. */
  readonly editingQueued: boolean;
  /** A message waits in the selected thread's queue. */
  readonly hasQueued: boolean;
  /** Its queued messages can only wait for the running turn to end. */
  readonly queueMustWait?: boolean;
  /** The agent did not answer the selected thread's Stop, so Force stop is offered. */
  readonly forceStoppable: boolean;
  /** The selected thread's latest run was stopped and nothing runs. */
  readonly resumable: boolean;
  /** A usage limit stopped the selected thread, and it can go on now. */
  readonly limited?: boolean;
  /** What the selected thread's goal takes now. */
  readonly goal?: GoalControls;
  /** The connection was lost and is being retried. */
  readonly reconnecting: boolean;
  /** The host a sandbox refusal notice offers to allow, if one does. */
  readonly allowableHost?: string | false | undefined;
  /** The default a fallback notice offers to use after all, by name, if one shows. */
  readonly fallbackFor?: string | null | undefined;
  /** The open thread's next message starts a fresh session. */
  readonly startsFresh?: boolean | undefined;
  /** What the prompt's compact chip switches to; null without one. */
  readonly compactChoice?: string | null | undefined;
  /** Where a new thread can start, as the options of "New thread in...". */
  readonly projects: ReadonlyArray<PaletteOption>;
  readonly attachmentCount: number;
  /** Attached files that did not reach the MC. */
  readonly failedUploads?: number;
  /** The open thread's last message still waits for its files. */
  readonly canTakeBack?: boolean;
  readonly referenceCount: number;
}

/**
 * The composer's commands in this context, in display order. The host
 * appends the thread, source-control, settings, files, add-project and
 * terminal entries after these.
 */
export function buildPaletteCommands(context: PaletteContext): PaletteCommand[] {
  const list: PaletteCommand[] = [
    { id: "new", title: "New thread", keyOf: "thread.new", action: "thread.new" },
    ...(context.waitingDraft
      ? [
          {
            id: "waiting-draft",
            title: "Open the next unsent draft",
            keywords: "new thread failed waiting",
            action: "newThread.open",
          },
        ]
      : []),
    ...(context.projects.length > 0
      ? [
          {
            id: "new-in",
            title: "New thread in...",
            action: "palette.submenu",
            options: () => context.projects,
          },
        ]
      : []),
  ];
  const composing = context.newDraft || context.page || context.threadId !== null;
  if (composing) {
    list.push({
      id: "plan",
      title: context.interactionMode === "plan" ? "Switch to build mode" : "Switch to plan mode",
      keyOf: "composer.interactionMode.toggle",
      keywords: "interaction mode",
      action: "composer.interactionMode.toggle",
    });
    if (context.newDraft) {
      list.push(
        {
          id: "project",
          title: "Change project",
          keywords: "repository folder",
          action: "composer.projectPicker.toggle",
        },
        {
          id: "workspace",
          title: "Change workspace",
          keywords: "checkout worktree",
          action: "composer.workspacePicker.toggle",
        },
        {
          id: "branch",
          title: context.workspaceMode === "new-worktree" ? "Change base branch" : "Change branch",
          keywords: "git ref",
          action: "composer.branchPicker.toggle",
        },
      );
    }
    if (context.page) {
      list.push(
        {
          id: "ask-project",
          title: "Change where an ask runs",
          keywords: "project agent",
          action: "composer.workspacePicker.toggle",
        },
        {
          id: "block-kind",
          title: "Change the kind of block",
          keywords: "heading checklist callout visualize",
          action: "composer.branchPicker.toggle",
        },
      );
    }
    list.push(
      {
        id: "model",
        title: "Change model",
        keyOf: "composer.modelPicker.toggle",
        action: "composer.modelPicker.toggle",
      },
      {
        id: "reasoning",
        title: "Change reasoning effort",
        keyOf: "composer.effortPicker.toggle",
        keywords: "effort thinking",
        action: "composer.effortPicker.toggle",
      },
      // Unbound by default, as on the desktop: keymap.json gives them keys.
      {
        id: "effort-up",
        title: "Increase reasoning effort",
        keywords: "effort thinking step composer.increaseEffort",
        action: "composer.increaseEffort",
      },
      {
        id: "effort-down",
        title: "Decrease reasoning effort",
        keywords: "effort thinking step composer.decreaseEffort",
        action: "composer.decreaseEffort",
      },
      {
        id: "options",
        title: "Change model options",
        keywords: "traits fast mode thinking provider settings",
        action: "composer.optionsPicker.toggle",
      },
      {
        id: "runtime",
        title: "Change runtime access",
        keyOf: "composer.runtimePicker.toggle",
        keywords: "permissions approval sandbox",
        action: "composer.runtimePicker.toggle",
      },
      {
        id: "editor",
        title: "Edit prompt in $EDITOR",
        keyOf: "composer.editor.open",
        keywords: "vim editor compose",
        action: "composer.editor.open",
      },
      {
        id: "stash",
        title: "Stash this prompt",
        keyOf: "composer.stash",
        keywords: "draft save later set aside",
        action: "composer.stash",
      },
      {
        id: "stash-restore",
        title: "Restore a stashed prompt",
        keywords: "draft stash list bring back",
        action: "composer.stash.menu",
      },
      {
        id: "stash-delete",
        title: "Delete a stashed prompt",
        keywords: "draft stash remove",
        action: "composer.stash.delete",
      },
    );
  }
  if (context.threadId !== null && context.hasProposedPlan) {
    list.push({
      id: "implement",
      title: "Implement plan",
      keyOf: "plan.implement",
      action: "plan.implement",
    });
  }
  if (context.childRequestKey) {
    list.push({
      id: "child-request",
      title: "Open the subagent's request",
      keywords: "approval question answer needs review",
      action: "thread.open",
      payload: { key: context.childRequestKey },
    });
  }
  // The one way to it from the keyboard that leaves a queued edit and the draft alone.
  if (context.stoppable) {
    list.push({
      id: "stop-turn",
      title: "Stop the turn",
      keyOf: "composer.interrupt",
      keywords: "interrupt cancel agent",
      action: "composer.interrupt",
    });
  }
  if ((context.threadId !== null || context.newDraft) && !context.editingQueued) {
    list.push({
      id: "send-and-start-new",
      title: "Send and start a new thread",
      keyOf: SEND_AND_START_NEW,
      keywords: "send background message next compose",
      action: SEND_AND_START_NEW,
    });
  }
  // As the desktop's send menu: a message that waits for the running turn.
  if (context.threadId !== null && context.running && !context.editingQueued) {
    list.push({
      id: "queue-message",
      title: "Queue message",
      keywords: "queue follow-up after this turn send wait",
      action: "composer.submit.queue",
    });
  }
  if (context.threadId !== null && context.editingQueued) {
    list.push({
      id: "queue-cancel-edit",
      title: "Cancel editing the queued message",
      keywords: "queue edit escape",
      action: "composer.queue.cancelEdit",
    });
  }
  if (context.threadId !== null && context.hasQueued) {
    if (!context.queueMustWait)
      list.push({
        id: "queue-send-now",
        title: "Send a queued message now",
        keyOf: "composer.queue.sendNow",
        keywords: "queue steer promote",
        action: "composer.queue.sendNow",
      });
    list.push(
      {
        id: "queue-edit",
        title: "Edit a queued message",
        keyOf: "composer.queue.edit",
        keywords: "queue modify change",
        action: "composer.queue.edit",
      },
      {
        id: "queue-remove",
        title: "Remove a queued message",
        keyOf: "composer.queue.remove",
        keywords: "queue cancel delete",
        action: "composer.queue.remove",
      },
    );
  }
  if (context.threadId !== null && context.queueHeld) {
    list.push({
      id: "resume-queue",
      title: "Resume the queue",
      keyOf: "composer.queue.resume",
      keywords: "held queued messages continue",
      action: "composer.queue.resume",
    });
  }
  if (context.threadId !== null && context.forceStoppable) {
    list.push({
      id: "force-stop",
      title: "Force stop",
      keyOf: "composer.forceStop",
      keywords: "kill agent not responding stop",
      action: "composer.forceStop",
    });
  }
  if (context.threadId !== null && (context.resumable || context.limited)) {
    list.push({
      id: "resume-run",
      title: context.limited ? "Resume thread" : "Resume",
      keyOf: "composer.run.resume",
      keywords: "stopped turn continue run usage limit",
      action: "composer.run.resume",
    });
  }
  if (context.goal?.clear) {
    list.push({
      id: "clear-goal",
      title: "Clear the goal",
      keyOf: CLEAR_GOAL,
      keywords: "remove stop /goal clear",
      action: CLEAR_GOAL,
    });
  }
  if (context.goal?.resume) {
    list.push({
      id: "resume-goal",
      title: "Resume the goal",
      keyOf: RESUME_GOAL,
      keywords: "continue paused blocked limit /goal resume",
      action: RESUME_GOAL,
    });
  }
  if (context.reconnecting) {
    list.push({
      id: "connection-retry",
      title: "Retry now",
      keyOf: "connection.retry",
      keywords: "reconnect connection offline server",
      action: "connection.retry",
    });
  }
  if (context.fallbackFor) {
    list.push(
      {
        id: "fallback-use-default",
        title: `Use ${context.fallbackFor}`,
        keywords: "default model fallback out of usage notice",
        action: "composer.fallback.useDefault",
      },
      {
        id: "fallback-dismiss",
        title: "Dismiss the fallback model notice",
        keywords: "out of usage hide",
        action: "composer.fallback.dismiss",
      },
    );
  }
  if (context.startsFresh) {
    list.push({
      id: "fresh-dismiss",
      title: "Continue the current session",
      keywords: "clear fresh new session dismiss cancel notice",
      action: "composer.fresh.dismiss",
    });
  }
  if (context.compactChoice) {
    list.push({
      id: "compact-first",
      title: context.compactChoice,
      keyOf: "composer.compactFirst.toggle",
      keywords: "idle claude history context tokens summary next message",
      action: "composer.compactFirst.toggle",
    });
  }
  if (context.threadId !== null && context.allowableHost) {
    list.push({
      id: "allow-host",
      title: `Allow ${context.allowableHost}`,
      keyOf: "composer.notice.allowHost",
      keywords: "sandbox refused host network",
      action: "composer.notice.allowHost",
    });
  }
  if (composing && context.referenceCount > 0) {
    list.push({
      id: "remove-reference",
      title: "Remove last file or model reference",
      keywords: "mention chip context",
      action: "composer.reference.remove",
    });
  }
  if (composing) {
    list.push({
      id: "attach-file",
      title: "Attach a file…",
      keywords: "upload image path",
      action: "composer.attach",
    });
  }
  if (composing && context.failedUploads) {
    list.push({
      id: "retry-uploads",
      title: "Retry failed uploads",
      keywords: "attachment file again",
      action: "composer.attachment.retry",
    });
  }
  if (composing && context.canTakeBack) {
    list.push({
      id: "take-back",
      title: "Take back the message being sent",
      keywords: "undo send upload edit",
      action: "composer.outgoing.takeBack",
    });
  }
  if (composing && context.attachmentCount > 0) {
    list.push({
      id: "remove-attachment",
      title: "Remove last attachment",
      keywords: "image clear",
      action: "composer.attachment.remove",
    });
  }
  return list;
}

/** Suggestions shown for a query, over every command's options together. */
const SUGGESTION_LIMIT = 3;

/** "New thread in..." and "shop" read "New thread in shop"; "Change theme" and "Dracula", "Change theme: Dracula". */
const stemOf = (title: string) => title.replace(/\s*(?:\.\.\.|…)$/u, "");

const asCommand = (parent: PaletteCommand, option: PaletteOption, title: string) => ({
  id: `${parent.id}:${JSON.stringify(option.payload ?? option.action)}`,
  title,
  ...(option.hint ? { hint: option.hint } : {}),
  action: option.action,
  payload: option.payload,
});

/**
 * The options, inside every command that has some, that a query names: each word is
 * the command's or in the option's own name, and one at least is the option's. A
 * query that only names the command wants the command itself.
 */
export function suggestOptions(
  commands: ReadonlyArray<PaletteCommand>,
  query: string,
): PaletteCommand[] {
  const typed = query.trim().toLowerCase();
  if (typed === "") return [];
  const found = commands.flatMap((parent) => {
    if (!parent.options) return [];
    const stem = stemOf(parent.title);
    const lead = stem.toLowerCase();
    const words = lead.split(/\s+/);
    const named = typed.startsWith(`${lead} `) || typed.startsWith(`${lead}:`);
    const wanted = named
      ? typed.slice(lead.length + 1).trim()
      : typed
          .split(/\s+/)
          .filter((word) => !words.some((own) => own.startsWith(word)))
          .join(" ");
    if (wanted === "") return [];
    return parent.options().flatMap((option) => {
      const name = option.title.toLowerCase();
      if (!wanted.split(/\s+/).every((word) => name.includes(word))) return [];
      const title = `${stem}${stem === parent.title ? ":" : ""} ${option.title}`;
      const rank = name === wanted ? 0 : name.startsWith(wanted) ? 1 : 2;
      return [{ rank, command: asCommand(parent, option, title) }];
    });
  });
  return found
    .toSorted((a, b) => a.rank - b.rank)
    .slice(0, SUGGESTION_LIMIT)
    .map(({ command }) => command);
}

export interface PaletteOptions {
  readonly state: PropertyMap;
  readonly mode: () => TuiMode;
  readonly setMode: (mode: TuiMode) => void;
  readonly context: () => PaletteContext;
  /** Entries other areas contribute, listed after the composer's. */
  readonly extraCommands?: () => ReadonlyArray<PaletteCommand>;
  /** Run a command's action through the host. */
  readonly run: (action: string, payload?: unknown) => void;
  /** The keys as they are bound now: what a command's `keyOf` shows. */
  readonly keyName?: KeyNameOf;
  /** Pins the project a command is about (its payload's `projectKey`). */
  readonly pinning?: ProjectPinning;
  /** The palette's inner width and the rows its list may take. */
  readonly viewport?: () => { readonly width: number; readonly maxRows: number };
}

export interface Palette {
  readonly dispatch: (action: string, payload?: unknown) => boolean;
  /** The context changed while open: re-list. */
  readonly sync: () => void;
  /** The layout gives an open palette rows above the prompt. */
  readonly isOpen: () => boolean;
}

const CLOSED: TuiPaletteState = {
  open: false,
  query: "",
  submenu: "",
  hint: "",
  commands: [],
  index: 0,
  rows: [],
};

/** CommandPalette's rows: a window of `maxRows` around the highlighted command. */
export function paletteRows(
  commands: ReadonlyArray<{ readonly title: string; readonly hint?: string | undefined }>,
  selectedIndex: number,
  width: number,
  maxRows: number,
): TuiPaletteState["rows"] {
  const labelRoom = Math.max(8, width - 12);
  const window = Math.max(1, maxRows);
  const start = Math.min(
    Math.max(0, selectedIndex - Math.floor(window / 2)),
    Math.max(0, commands.length - window),
  );
  return commands.slice(start, start + window).map((command, offset) => {
    const index = start + offset;
    const active = index === selectedIndex;
    return {
      index,
      active,
      text: styled(
        chunk(active ? "▸ " : "  ", { fg: active ? THEME.accent : THEME.dim }),
        chunk(clip(command.title, labelRoom), { fg: active ? THEME.text : THEME.dim }),
        command.hint ? chunk(`  ${command.hint}`, { fg: active ? THEME.bg : THEME.dim }) : null,
      ),
    };
  });
}

export function createPalette(options: PaletteOptions): Palette {
  let open = false;
  let query = "";
  let index = 0;
  let listed: PaletteCommand[] = [];

  /** The command whose options are listed; null at the root. */
  let submenu: { readonly id: string; readonly title: string } | null = null;

  const search = (commands: ReadonlyArray<PaletteCommand>, wanted: string) => {
    // filterCommands ranks by title/keywords; `run` is unused here.
    const byId = new Map(commands.map((command) => [command.id, command]));
    const asCommands: Command[] = commands.map((command) => ({ ...command, run: () => {} }));
    return filterCommands(asCommands, wanted).map((command) => byId.get(command.id)!);
  };

  const filtered = (): PaletteCommand[] => {
    const commands = [
      ...buildPaletteCommands(options.context()),
      ...(options.extraCommands?.() ?? []),
    ];
    const parent = commands.find((command) => command.id === submenu?.id);
    if (submenu !== null && !parent?.options) submenu = null;
    const typed = query.trim().toLowerCase();
    if (parent?.options) {
      const own = parent.options().map((option) => asCommand(parent, option, option.title));
      const words = typed.split(/\s+/);
      const matching = own.filter(({ title }) =>
        words.every((word) => title.toLowerCase().includes(word)),
      );
      // Nothing here has that name: look everywhere.
      if (matching.length > 0 || typed === "") return matching;
    }
    const found = search(commands, query);
    const suggested = suggestOptions(commands, query);
    if (suggested.length === 0) return found;
    // Behind the commands named so, ahead of those matched by a keyword or loosely.
    const weaker = found.findIndex(({ title }) => !title.toLowerCase().includes(typed));
    return found.toSpliced(weaker < 0 ? found.length : weaker, 0, ...suggested);
  };

  /** How to pin the project the highlighted command is about, if it is about one. */
  const highlightedPin = () => {
    const about = listed[index]?.payload as
      | { projectKey?: unknown; projectKeys?: ReadonlyArray<string> }
      | undefined;
    const key = about?.projectKeys?.[0] ?? about?.projectKey;
    const projectId = typeof key === "string" ? idFromKey(key) : null;
    return projectId === null ? null : (options.pinning?.(projectId) ?? null);
  };

  /** `under` is the command to keep highlighted, wherever it is listed now. */
  const publish = (under?: string) => {
    if (!open) {
      options.state.set("palette", CLOSED);
      return;
    }
    const keyName = options.keyName ?? DEFAULT_KEY_NAMES;
    listed = filtered().map((command) =>
      command.keyOf ? { ...command, hint: keyName(command.keyOf) ?? "" } : command,
    );
    const kept = listed.findIndex((command) => command.id === under);
    index = kept >= 0 ? kept : listed.length === 0 ? 0 : Math.min(index, listed.length - 1);
    const viewport = options.viewport?.() ?? { width: 80, maxRows: 10 };
    const pin = highlightedPin();
    options.state.set("palette", {
      open: true,
      query,
      submenu: submenu?.title ?? "",
      hint: [
        "↑/↓ select · Enter run",
        ...(pin ? keyed(keyName("palette.pin", "command"), pin.label.toLowerCase()) : []),
        `Esc ${submenu ? "back" : "close"}`,
      ].join(" · "),
      commands: listed.map((command) => ({
        id: command.id,
        title: command.title,
        hint: command.hint ?? "",
        action: command.action,
      })),
      index,
      rows: paletteRows(
        listed,
        index,
        viewport.width,
        // The list's rows less the hint (ChatView's pickerContentRows - 1).
        Math.max(1, viewport.maxRows - 1),
      ),
    } satisfies TuiPaletteState);
  };

  /** List this command's options, or the root, afresh. */
  const show = (next: typeof submenu) => {
    submenu = next;
    query = "";
    index = 0;
  };

  const close = () => {
    if (!open) return;
    open = false;
    show(null);
    if (options.mode() === "command") options.setMode("compose");
    publish();
  };

  const runAt = (at: number) => {
    const command = listed[at];
    if (command?.action === "palette.submenu") {
      show({ id: command.id, title: command.title });
      publish();
      return;
    }
    close();
    if (command) options.run(command.action, command.payload);
  };

  publish();

  return {
    sync: () => {
      if (open) publish(listed[index]?.id);
    },
    isOpen: () => open,
    dispatch: (action, payload) => {
      switch (action) {
        case "palette.open":
          // The shortcut toggles, like the web app's.
          if (open) close();
          else {
            open = true;
            show(null);
            options.setMode("command");
            publish();
          }
          return true;
        case "palette.close":
          close();
          return true;
        // Escape: out of a submenu first, then out of the palette.
        case "palette.back":
          if (submenu === null) close();
          else {
            show(null);
            publish();
          }
          return true;
        // Backspace: declined while there is text to delete, or nothing to leave.
        case "palette.submenu.leave":
          if (submenu === null || query !== "") return false;
          show(null);
          publish();
          return true;
        case "palette.query.set": {
          const next = (payload as { query?: unknown } | undefined)?.query;
          query = typeof next === "string" ? next : "";
          index = 0;
          publish();
          return true;
        }
        case "palette.next":
        case "palette.previous": {
          if (listed.length === 0) return true;
          const delta = action === "palette.next" ? 1 : -1;
          index = (index + delta + listed.length) % listed.length;
          publish();
          return true;
        }
        // Pin or unpin the highlighted project; the palette stays on it.
        case "palette.pin": {
          const pin = open ? highlightedPin() : null;
          pin?.run();
          return pin !== null;
        }
        case "palette.run": {
          if (!open) return true;
          // By row (a click), by id, or the highlighted command (Enter).
          const at = (payload as { index?: unknown } | undefined)?.index;
          const id = (payload as { id?: unknown } | undefined)?.id;
          const byId = typeof id === "string" ? listed.findIndex((entry) => entry.id === id) : -1;
          runAt(typeof at === "number" ? at : byId >= 0 ? byId : index);
          return true;
        }
        default:
          return false;
      }
    },
  };
}
