// The terminal client's keymap: the chords each input mode binds (published to
// QML as `keybindings.layers`, one `Keymap` per mode in ShellKeymap.qml) and the
// reference grouped by context that the Settings overlay lists. Every chord a
// layer binds must appear in the reference (`chords`); keymap.test.ts checks it.

/** Sends the prompt as Enter does, and opens a fresh new-thread draft. */
export const SEND_AND_START_NEW = "composer.submit.startNew";

/** Take the thread's goal away, or have its agent go on with one that stopped short. */
export const CLEAR_GOAL = "composer.goal.clear";
export const RESUME_GOAL = "composer.goal.resume";

/** The keys that can follow the leader (^X), and the host action each runs. */
export const LEADER_ACTIONS: ReadonlyArray<{
  readonly key: string;
  readonly title: string;
  /** What the reference's one-line list of them calls it. */
  readonly short: string;
  readonly action: string;
}> = [
  { key: "n", short: "new", title: "New thread", action: "thread.new" },
  {
    key: "u",
    short: "send + new",
    title: "Send and start a new thread",
    action: SEND_AND_START_NEW,
  },
  { key: "k", short: "commands", title: "Command palette", action: "palette.open" },
  { key: "f", short: "filter", title: "Filter threads", action: "sidebar.filter.focus" },
  { key: "/", short: "find", title: "Find in thread", action: "thread.find.open" },
  { key: "l", short: "panel", title: "Source-control panel", action: "rightPanel.toggle" },
  { key: "a", short: "agents", title: "Agents panel", action: "agents.toggle" },
  { key: "t", short: "side chat", title: "Side chat", action: "sideChat.new" },
  { key: "z", short: "close it", title: "Close the side chat", action: "sideChat.close" },
  { key: "e", short: "terminal", title: "Terminal", action: "terminal.toggle" },
  { key: "s", short: "settings", title: "Settings", action: "settings.open" },
  { key: "b", short: "files", title: "Browse files", action: "files.open" },
  { key: "p", short: "Spaces", title: "Spaces", action: "space.open" },
  { key: "o", short: "flows", title: "Flows", action: "flows.open" },
  { key: "q", short: "resume queue", title: "Resume the queue", action: "composer.queue.resume" },
  {
    key: "g",
    short: "send now",
    title: "Send a queued message now",
    action: "composer.queue.sendNow",
  },
  { key: "m", short: "edit", title: "Edit a queued message", action: "composer.queue.edit" },
  {
    key: "d",
    short: "remove queued",
    title: "Remove a queued message",
    action: "composer.queue.remove",
  },
  { key: "i", short: "stop the turn", title: "Stop the turn", action: "composer.interrupt" },
  { key: "x", short: "force stop", title: "Force stop", action: "composer.forceStop" },
  {
    key: "h",
    short: "stop heavy",
    title: "Stop a thread that uses a lot",
    action: "thread.heavy.stop",
  },
  { key: "r", short: "resume", title: "Resume", action: "composer.run.resume" },
  { key: "y", short: "clear goal", title: "Clear the goal", action: CLEAR_GOAL },
  { key: "j", short: "resume goal", title: "Resume the goal", action: RESUME_GOAL },
  {
    key: "w",
    short: "allow host",
    title: "Allow the refused host",
    action: "composer.notice.allowHost",
  },
  { key: "c", short: "retry now", title: "Retry now", action: "connection.retry" },
];

/** The reference's line for the leader, naming each of `actions` by the key that follows it now. */
const leaderLine = (actions: ReadonlyArray<readonly [key: string | undefined, short: string]>) =>
  `Leader: ${actions.flatMap(([key, short]) => (key === undefined ? [] : [`${key} ${short}`])).join(" · ")}`;

export interface KeyBinding {
  /** How the reference shows the chord. */
  readonly keys: string;
  readonly description: string;
  /** The Keymap chords this entry documents (opentui-qml key strings). */
  readonly chords?: ReadonlyArray<string>;
  /** The one layer this entry is about, where its chords mean something else in another. */
  readonly mode?: string;
  /** The line that lists the leader's letters, rebuilt from the live layer. */
  readonly leader?: boolean;
  /** Actions this entry describes, for a chord several entries share (← in Files and the planner). */
  readonly actions?: ReadonlyArray<string>;
}

export interface KeyBindingGroup {
  readonly title: string;
  readonly bindings: ReadonlyArray<KeyBinding>;
  /** Descriptions wrap onto more rows instead of being cut at the pane's edge. */
  readonly inFull?: boolean;
}

const OVERLAYS = "Overlays (palette / diff / files / Spaces / pickers)";

export const KEYBINDING_GROUPS: ReadonlyArray<KeyBindingGroup> = [
  {
    title: "Global",
    bindings: [
      { keys: "^C", description: "Quit", chords: ["ctrl+c"] },
      { keys: "^K", description: "Command palette", chords: ["ctrl+k"] },
      { keys: "^N", description: "New thread", chords: ["ctrl+n"] },
      {
        keys: "^F",
        description: "Filter threads: ↑/↓ choose, Enter opens, Esc clears",
        chords: ["ctrl+f"],
      },
      { keys: "^L", description: "Toggle source-control panel", chords: ["ctrl+l"] },
      { keys: "F1", description: "Keys for what has focus", chords: ["f1"] },
      {
        keys: "^PageDown/^PageUp",
        description: "Next / previous tab (threads and plugin pages)",
        chords: ["ctrl+pagedown", "ctrl+pageup"],
      },
      {
        keys: "^X …",
        description: leaderLine(LEADER_ACTIONS.map((entry) => [entry.key, entry.short])),
        leader: true,
        chords: [
          "ctrl+x",
          "n",
          "u",
          "k",
          "f",
          "/",
          "l",
          "a",
          "e",
          "s",
          "b",
          "p",
          "o",
          "q",
          "g",
          "m",
          "d",
          "i",
          "x",
          "h",
          "r",
          "y",
          "j",
          "w",
          "c",
        ],
      },
    ],
  },
  {
    title: "Conversation",
    bindings: [
      {
        keys: "Alt+↑/↓",
        description: "Previous / next thread, from the terminal too",
        chords: ["alt+up", "alt+down"],
      },
      {
        keys: "Alt+1…9",
        description: "Jump to the Nth thread, from the terminal too",
        chords: ["alt+1", "alt+2", "alt+3", "alt+4", "alt+5", "alt+6", "alt+7", "alt+8", "alt+9"],
      },
      { keys: "Alt+C", description: "Copy the thread, or its pull request", chords: ["alt+c"] },
      {
        keys: "Alt+H",
        description: "Compact a long idle thread before the next message, or keep its history",
        chords: ["alt+h"],
      },
      {
        keys: "PageUp/PageDown",
        description: "Scroll the conversation",
        chords: ["pageup", "pagedown"],
      },
      {
        keys: "Enter/↓ · Shift+Enter/↑",
        description: "Find in thread: next / previous match",
        chords: ["return", "down", "shift+return", "up"],
        mode: "find",
      },
      {
        keys: "Esc",
        description: "Find in thread: close, staying at the match",
        chords: ["escape"],
        mode: "find",
      },
      {
        keys: "Alt+W · Alt+←/→",
        description: "Code block with a wide line: wrap on / off, then slide it sideways",
        chords: ["alt+w", "alt+left", "alt+right"],
      },
      {
        keys: "Ctrl+Home / Ctrl+End",
        description: "Start / end of the conversation (Home and End stay the prompt's cursor)",
        chords: ["ctrl+home", "ctrl+end"],
      },
      {
        keys: "Enter",
        description: "Send the reply · on a Space page: write a block, or ask an agent",
        chords: ["return"],
      },
      {
        keys: "^X u · Ctrl+Alt+Enter",
        description: "Send, and start a new thread (the second where the terminal can send it)",
        chords: ["ctrl+alt+return"],
      },
      {
        keys: "↑/↓",
        description: "Earlier prompts · walk approvals when the prompt is empty",
        chords: ["up", "down"],
      },
      { keys: "^G", description: "Edit the prompt in $EDITOR", chords: ["ctrl+g"] },
      { keys: "^Z", description: "Undo the last thing done to the prompt" },
      { keys: "^↑/^↓", description: "Resize the prompt", chords: ["ctrl+up", "ctrl+down"] },
      {
        keys: "^B / Shift+Tab",
        description: "Toggle plan / build mode",
        chords: ["ctrl+b", "shift+tab"],
      },
      {
        keys: "Tab · Shift+Tab",
        description: "In a list: nest the item under the one above / move it back out",
        chords: ["tab", "shift+tab"],
      },
      { keys: "^O", description: "Runtime access picker", chords: ["ctrl+o"] },
      { keys: "Ctrl+Shift+M", description: "Model picker", chords: ["ctrl+shift+m"] },
      { keys: "Ctrl+Shift+E", description: "Effort picker", chords: ["ctrl+shift+e"] },
      {
        keys: "unbound",
        description:
          "Step the effort up / down: bind composer.increaseEffort / composer.decreaseEffort in keymap.json",
      },
      { keys: "^Y", description: "Implement the proposed plan", chords: ["ctrl+y"] },
      { keys: "^A / ^R", description: "Approve / decline a request", chords: ["ctrl+a", "ctrl+r"] },
      {
        keys: "Alt+R",
        description: "Decline a request, telling the agent the prompt's text (Claude only)",
        chords: ["alt+r"],
      },
      {
        keys: "^S / ^X",
        description: "Always allow a request this session / cancel it",
        chords: ["ctrl+s", "ctrl+x"],
      },
      {
        keys: "^S",
        description: "Stash the prompt for later / list the stash when it is empty",
        chords: ["ctrl+s"],
        mode: "global",
      },
      { keys: "^U", description: "Reopen a pending question", chords: ["ctrl+u"] },
      {
        keys: "Space",
        description: "Question: toggle an option",
        chords: ["space"],
        mode: "userInput",
      },
      {
        keys: "Tab · Shift+Tab",
        description: "Question: next / previous question or request, answered or not",
        chords: ["tab", "shift+tab"],
        mode: "userInput",
      },
      {
        keys: "^L",
        description: "Secret card: open the page to sign in on",
        chords: ["ctrl+l"],
        mode: "userInput",
      },
      {
        keys: "^R",
        description: "Secret card: answer from a secret provider",
        chords: ["ctrl+r"],
        mode: "userInput",
      },
      { keys: "Esc", description: "Clear the draft / stop the turn", chords: ["escape"] },
      {
        keys: "^P",
        description: "Prompt ⇄ terminal · on a Space page: prompt ⇄ the page",
        chords: ["ctrl+p"],
      },
    ],
  },
  {
    title: "Terminal",
    bindings: [
      { keys: "^E", description: "Show / hide the terminal", chords: ["ctrl+e"] },
      { keys: "^P", description: "Focus prompt ⇄ terminal", chords: ["ctrl+p"] },
      { keys: "^↑/^↓", description: "Resize the terminal", chords: ["ctrl+up", "ctrl+down"] },
      { keys: "^O", description: "Copy the terminal viewport", chords: ["ctrl+o"] },
      {
        keys: "Shift+PageUp/PageDown",
        description: "Scroll back by a page",
        chords: ["shift+pageup", "shift+pagedown"],
      },
      {
        keys: "Shift+↑/↓",
        description: "Scroll back by a line",
        chords: ["shift+up", "shift+down"],
      },
      { keys: "tabs", description: "Click a number to switch · ✕ close · + new" },
    ],
  },
  {
    title: "Source control",
    bindings: [
      { keys: "↑/↓", description: "Move between git actions", chords: ["up", "down"] },
      { keys: "Enter", description: "Run the action / copy the PR link", chords: ["return"] },
      { keys: "Esc", description: "Return to the conversation", chords: ["escape"] },
      { keys: "^L", description: "Close the panel", chords: ["ctrl+l"] },
      { keys: "x", description: "Dismiss the last action's log", chords: ["x"] },
      {
        keys: "Tab",
        description: "Commit message: let the writer model write it",
        chords: ["tab"],
      },
      { keys: "^F", description: "Commit message: choose its files", chords: ["ctrl+f"] },
    ],
  },
  {
    title: "Agents",
    bindings: [
      { keys: "^X a", description: "Show / hide the agents panel", chords: ["ctrl+x", "a"] },
      { keys: "F6", description: "Between a thread and its side chat", chords: ["f6"] },
      {
        keys: "panel",
        description: "! needs you (an approval or a question) · ● working · ✓ done · ✗ failed",
      },
      { keys: "↑/↓ · k/j", description: "Move between workers", chords: ["up", "down", "k", "j"] },
      { keys: "Enter", description: "Open the worker's thread", chords: ["return"] },
      { keys: "c", description: "Interrupt the worker's run (asks first)", chords: ["c"] },
      { keys: "u", description: "Back to the thread that started this one", chords: ["u"] },
      { keys: "^L", description: "Toggle source-control panel", chords: ["ctrl+l"] },
      { keys: "Esc / ^P", description: "Return to the conversation", chords: ["escape", "ctrl+p"] },
    ],
  },
  {
    title: OVERLAYS,
    bindings: [
      { keys: "↑/↓ · j/k", description: "Move the selection", chords: ["up", "down", "j", "k"] },
      {
        keys: "Enter · →",
        description:
          "Run / open / apply · Spaces: follow a link, edit a block, open a section, see an image",
        chords: ["return", "right"],
      },
      {
        keys: "← · Backspace",
        description:
          "Files: up a folder · Spaces: up a level · Command palette: back from a list with nothing typed",
        chords: ["left", "backspace"],
      },
      {
        keys: "s · i · o",
        description:
          "File: rendered / source, edit, open in the environment's editor · o: opens the file a tool call's diff names · i: Settings imports agent sessions, Spaces a Markdown file",
        chords: ["s", "i", "o"],
      },
      {
        keys: "← / →",
        description: "Planner list: scroll sideways to columns wider than the pane",
        chords: ["left", "right"],
        actions: ["section.scrollLeft", "section.scrollRight"],
      },
      {
        keys: "PageUp/PageDown",
        description: "Scroll a file, diff, settings, Spaces or a long error in the status history",
        chords: ["pageup", "pagedown"],
      },
      { keys: "Esc", description: "Back / close", chords: ["escape"] },
      {
        keys: "^F / ^D",
        description: "Model picker: favourite / hide the highlighted model, or show a hidden one",
        chords: ["ctrl+f", "ctrl+d"],
        actions: ["select.favorite", "select.hide"],
      },
      {
        keys: "^⇧P",
        description: "Project pickers and command palette: pin or unpin the highlighted project",
        chords: ["ctrl+shift+p"],
        actions: ["select.pin", "palette.pin"],
      },
      {
        keys: "Space",
        description: "Project filter: add or remove the highlighted project",
        chords: ["space"],
        actions: ["select.toggle"],
      },
      {
        keys: "^P",
        description: "Back to the prompt from any pane · Spaces: the open page's prompt",
        chords: ["ctrl+p"],
      },
      { keys: "s", description: "Diff: toggle split / stacked", chords: ["s"] },
      {
        keys: "h",
        description: "Diff: choose a commit of the branch, or another diff",
        chords: ["h"],
        actions: ["repo.reviewCommit"],
        mode: "diff",
      },
      {
        keys: "y / n",
        description:
          "Delete a thread: confirm / keep · Spaces: copy a page as Markdown / new Space, page or block",
        chords: ["y", "n"],
      },
      {
        keys: "r",
        description:
          "Settings: rebind a key · Files: list again · Diff: load again · Spaces: restore from the trash",
        chords: ["r"],
      },
      {
        keys: "e",
        description:
          "Settings: environments · Files: edit in $EDITOR · Spaces: rename a Space, page or deck, edit a block or slide",
        chords: ["e"],
      },
      {
        keys: "b",
        description: "Settings: load balancing",
        chords: ["b"],
        mode: "settings",
      },
      {
        keys: "c",
        description: "Diff: note a line for the prompt · File: copy its text · Spaces: comment",
        chords: ["c"],
      },
      { keys: "a", description: "Spaces: new page inside the selected page", chords: ["a"] },
      { keys: "m", description: "Spaces: move a page, block or slide", chords: ["m"] },
      {
        keys: "d · D",
        description:
          "Spaces: delete a Space, block or slide, trash a page or deck · delete a trashed one for good",
        chords: ["d", "shift+d"],
      },
      {
        keys: "Space · x",
        description:
          "Spaces: tick / untick a checklist item, resolve / reopen a comment, open / close a section",
        chords: ["space", "x"],
      },
      { keys: "w", description: "Spaces: copy a block, code without its fence", chords: ["w"] },
      {
        keys: ".",
        description:
          "Spaces: a block's menu, a heading's level, an alert's kind, code's language, a table's cells",
        chords: ["."],
      },
      {
        keys: "tab / shift+tab",
        description: "Spaces: indent / outdent a list item",
        chords: ["tab", "shift+tab"],
        mode: "space",
      },
      { keys: "l", description: "Spaces: link a subpage", chords: ["l"] },
      { keys: "u", description: "Spaces: give a page an update", chords: ["u"] },
      { keys: "t", description: "Spaces: write a page from a thread", chords: ["t"] },
      { keys: "h", description: "Spaces: a page's history", chords: ["h"] },
      {
        keys: "/ · b · K",
        description: "Spaces: search it · a page's links · its dead links",
        chords: ["/", "b", "shift+k"],
      },
      {
        keys: "f",
        description: "Spaces: a page's own file",
        chords: ["f"],
      },
      {
        keys: "C · O",
        description: "Spaces: make an ordinary page of this one in a Space · open it",
        chords: ["shift+c", "shift+o"],
      },
      {
        keys: "A · s · o · z",
        description:
          "Spaces: ask an agent about a page or a deck · stop it · open its thread · clear it",
        chords: ["shift+a", "s", "o", "z"],
      },
      {
        keys: "g",
        description: "Spaces: ask for a chart, or ask again for the selected one",
        chords: ["g"],
      },
      {
        keys: "s · S",
        description: "Spaces: new deck / make a deck from the page",
        chords: ["s", "shift+s"],
      },
      {
        keys: "p · L · P",
        description:
          "Spaces: present a deck or publish a page · publish a deck · publish over Tailscale",
        chords: ["p", "shift+l", "shift+p"],
      },
      {
        keys: "Y · U",
        description: "Spaces: copy a published page's link · unpublish it",
        chords: ["shift+y", "shift+u"],
      },
      {
        keys: "v",
        description: "Spaces: the Space's images (n generates one, i adds a file)",
        chords: ["v"],
      },
      {
        keys: "Tab · ^Enter",
        description: "Add project: browse ⇄ edit, or complete and open folders · run the action",
        chords: ["tab", "ctrl+return"],
      },
      {
        keys: "j/k · ↑/↓ · Esc",
        description: "Thread list: next / previous · back to the prompt",
        chords: ["j", "k", "up", "down", "escape"],
      },
      {
        keys: "←/→ · m",
        description: "Thread list by project: close / open a folder · its menu",
        chords: ["left", "right", "m"],
      },
    ],
  },
];

/** Chord → host action, per input mode (`Shell.state.mode`). */
export type KeymapLayer = Readonly<Record<string, string>>;

const THREAD_JUMPS: KeymapLayer = Object.fromEntries(
  Array.from({ length: 9 }, (_, index) => [`alt+${index + 1}`, `thread.jump.${index + 1}`]),
);

const LEADER_LAYER: KeymapLayer = {
  ...Object.fromEntries(LEADER_ACTIONS.map((entry) => [entry.key, `leader.run.${entry.key}`])),
  up: "select.previous",
  down: "select.next",
  return: "select.confirm",
  escape: "leader.cancel",
};

/**
 * The prompt's chords (a reply or a new-thread draft). Keys an action cannot
 * use right now (↑/↓ without two approvals, ^A with nothing to approve, ^P
 * with the terminal hidden) are declined by the host and reach the editor.
 */
const COMPOSE: KeymapLayer = {
  "ctrl+k": "palette.open",
  "ctrl+n": "thread.new",
  "ctrl+f": "sidebar.filter.focus",
  "ctrl+l": "rightPanel.toggle",
  "ctrl+e": "terminal.toggle",
  "ctrl+p": "terminal.focus",
  "alt+up": "thread.previous",
  "alt+down": "thread.next",
  ...THREAD_JUMPS,
  pageup: "timeline.pageUp",
  pagedown: "timeline.pageDown",
  // A code block with a line wider than the timeline: wrap on / off, and slide it when off.
  // With none, the keys stay the prompt's own (word movement).
  "alt+w": "timeline.code.wrapFocused",
  "alt+left": "timeline.code.panLeft",
  "alt+right": "timeline.code.panRight",
  // Plain End stays the prompt's own cursor-to-end.
  "ctrl+end": "timeline.showEnd",
  "ctrl+home": "timeline.showStart",
  up: "approval.previous",
  down: "approval.next",
  "ctrl+up": "composer.grow",
  "ctrl+down": "composer.shrink",
  "ctrl+b, shift+tab": "composer.interactionMode.toggle",
  "ctrl+o": "composer.runtimePicker.toggle",
  "ctrl+shift+m": "composer.modelPicker.toggle",
  "ctrl+shift+e": "composer.effortPicker.toggle",
  "ctrl+g": "composer.editor.open",
  "ctrl+y": "plan.implement",
  "ctrl+a": "approval.approve",
  "ctrl+r": "approval.decline",
  "alt+r": "approval.reply",
  "ctrl+s": "approval.approveSession",
  "ctrl+x": "approval.cancel",
  "ctrl+u": "userInput.reopen",
  escape: "composer.escape",
  return: "composer.submit",
  "ctrl+alt+return": SEND_AND_START_NEW,
};
/** An open thread's prompt: what acts on the thread itself is not a new thread's. */
const CONVERSATION: KeymapLayer = {
  ...COMPOSE,
  "alt+c": "thread.copyReference",
  "alt+h": "composer.compactFirst.toggle",
  f6: "sideChat.switch",
};

/**
 * The chords each mode binds: the one source of the client's keys (no brick
 * declares its own Shortcut). Plain printable and editing keys reach a focused
 * prompt or field when no chord takes them.
 */
export const KEYMAP_LAYERS = {
  /**
   * Under every mode but the terminal drawer, which passes ^C to the shell.
   * "quit" is the action keymap.json files name (the host runs it as app.quit).
   */
  // ^X cancels a pending approval at the prompt (COMPOSE); with none the host
  // declines that, the key falls through to here, and it opens the leader layer.
  global: {
    "ctrl+c": "quit",
    "ctrl+p": "composer.focus",
    f1: "help.open",
    "ctrl+x": "leader.open",
    // As ^X: ^S answers an approval that can be allowed for the session (COMPOSE), else it stashes.
    "ctrl+s": "composer.stash",
    // Plugin pages are tabs beside the threads (the web's mod+alt+[ and ], which
    // a terminal reads as escape sequences).
    "ctrl+pagedown": "tabs.next",
    "ctrl+pageup": "tabs.previous",
  },
  compose: CONVERSATION,
  newThread: COMPOSE,
  // Over the prompt's own layers. The host declines both outside a list, and the keys go on to
  // what the prompt does with them.
  promptList: {
    tab: "composer.list.indent",
    "shift+tab": "composer.list.outdent",
  },
  userInput: {
    up: "userInput.previous",
    down: "userInput.next",
    space: "userInput.toggle",
    tab: "userInput.nextQuestion",
    "shift+tab": "userInput.previousQuestion",
    "ctrl+l": "userInput.signIn.open",
    "ctrl+r": "userInput.reference",
    return: "userInput.submit",
    escape: "userInput.defer",
    f6: "sideChat.switch",
  },
  revert: {
    up: "checkpoint.revert.previous",
    down: "checkpoint.revert.next",
    return: "checkpoint.revert.confirm",
    tab: "checkpoint.edit.files",
    escape: "checkpoint.revert.cancel",
  },
  terminal: {
    "ctrl+e": "terminal.toggle",
    "ctrl+p": "terminal.focus.toggle",
    "ctrl+up": "terminal.grow",
    "ctrl+down": "terminal.shrink",
    "ctrl+o": "terminal.copy",
    // Everything else is the shell's; a null in keymap.json gives it one of these back.
    "alt+up": "thread.previous",
    "alt+down": "thread.next",
    ...THREAD_JUMPS,
    f1: "help.open",
    "shift+pageup": "terminal.scroll.pageUp",
    "shift+pagedown": "terminal.scroll.pageDown",
    "shift+up": "terminal.scroll.lineUp",
    "shift+down": "terminal.scroll.lineDown",
  },
  command: {
    up: "palette.previous",
    down: "palette.next",
    return: "palette.run",
    escape: "palette.back",
    backspace: "palette.submenu.leave",
    "ctrl+k": "palette.open",
    // Declined on a row that names no project.
    "ctrl+shift+p": "palette.pin",
  },
  select: {
    up: "select.previous",
    down: "select.next",
    "return, tab": "select.confirm",
    escape: "select.close",
    pageup: "select.detail.pageUp",
    pagedown: "select.detail.pageDown",
    // Chords, not letters: a searchable picker's focused field takes printable keys.
    "ctrl+f": "select.favorite",
    "ctrl+d": "select.hide",
    "ctrl+shift+p": "select.pin",
    // Declined where nothing is picked by it, so a searchable picker's field still takes it.
    space: "select.toggle",
  },
  contextMenu: {
    "up, k": "contextMenu.previous",
    "down, j": "contextMenu.next",
    return: "contextMenu.run",
    escape: "contextMenu.close",
  },
  rename: { escape: "overlay.cancel" },
  join: { escape: "cluster.join.cancel" },
  ask: { escape: "ask.cancel" },
  leader: LEADER_LAYER,
  imagePreview: { escape: "image.close", left: "image.previous", right: "image.next" },
  confirmDelete: { y: "thread.delete.confirm", "n, escape": "overlay.cancel" },
  diff: {
    up: "diff.previous",
    down: "diff.next",
    tab: "diff.nextFile",
    "shift+tab": "diff.previousFile",
    "return, space": "diff.toggleFile",
    pageup: "diff.scrollUp",
    pagedown: "diff.scrollDown",
    s: "diff.toggleView",
    o: "diff.openFile",
    r: "diff.refresh",
    c: "context.diffNote",
    h: "repo.reviewCommit",
    "ctrl+k": "palette.open",
    "escape, ctrl+p": "diff.close",
  },
  files: {
    up: "files.previous",
    down: "files.next",
    pageup: "files.scrollUp",
    pagedown: "files.scrollDown",
    "return, right": "files.activate",
    "left, backspace": "files.up",
    s: "files.viewer.toggleSource",
    i: "files.editor.open",
    o: "files.openInEditor",
    c: "files.viewer.copy",
    "ctrl+k": "palette.open",
    e: "files.edit",
    r: "files.refresh",
    escape: "files.back",
    "ctrl+p": "rightPanel.blur",
  },
  settings: {
    "up, pageup": "settings.scrollUp",
    "down, pagedown": "settings.scrollDown",
    "escape, ctrl+p": "settings.close",
    "ctrl+k": "palette.open",
    "ctrl+n": "thread.new",
    r: "keymap.rebind.open",
    i: "settings.importSessions",
    e: "settings.environments",
    b: "settings.loadBalancing",
  },
  /** A settings page: its rows, then its one-line field and its yes / no question. */
  section: {
    "up, k": "section.previous",
    "down, j": "section.next",
    "return, space": "section.activate",
    left: "section.scrollLeft",
    right: "section.scrollRight",
    escape: "section.back",
    "ctrl+p": "section.close",
    "ctrl+k": "palette.open",
    "ctrl+n": "thread.new",
  },
  /** Spaces and their pages (`spaceState.ts`). */
  // A plugin page is shown: Esc goes back to the threads, ^K is the palette.
  pluginPage: { escape: "pluginTabs.leave", "ctrl+k": "palette.open" },
  space: {
    "up, k": "space.previous",
    "down, j": "space.next",
    pageup: "space.pageUp",
    pagedown: "space.pageDown",
    "return, right": "space.activate",
    "left, backspace": "space.back",
    escape: "space.leave",
    n: "space.new",
    a: "space.newInside",
    e: "space.edit",
    m: "space.move",
    d: "space.delete",
    "shift+d": "space.deleteForGood",
    r: "space.restore",
    h: "space.history",
    "/": "space.search",
    b: "space.links",
    "shift+k": "space.deadLinks",
    "space, x": "space.tick",
    c: "space.comment",
    "shift+a": "space.askAgent",
    o: "space.openAgentThread",
    z: "space.dismissAgent",
    l: "space.link",
    u: "space.update",
    y: "space.export",
    "shift+c": "space.copyPage",
    "shift+o": "space.openMadePage",
    w: "space.copyBlock",
    ".": "space.blockMenu",
    tab: "space.indent",
    "shift+tab": "space.outdent",
    p: "space.presentOrPublish",
    "shift+l": "space.publish",
    "shift+p": "space.publishTailscale",
    "shift+y": "space.copySiteLink",
    "shift+u": "space.unpublish",
    i: "space.import",
    t: "space.fromThread",
    s: "space.newDeckOrStopAgent",
    g: "space.visualize",
    "shift+s": "space.deckFromPage",
    v: "space.images",
    f: "space.files",
    "ctrl+k": "palette.open",
    "ctrl+p": "space.prompt",
  },
  /**
   * A Space page's prompt (`spaceState.ts`): the conversation's prompt controls, none of a
   * thread's (approvals, plans, the terminal); ^P gives the keys back to the page.
   */
  pagePrompt: {
    "ctrl+k": "palette.open",
    pageup: "space.pageUp",
    pagedown: "space.pageDown",
    "ctrl+up": "composer.grow",
    "ctrl+down": "composer.shrink",
    "ctrl+b, shift+tab": "composer.interactionMode.toggle",
    "ctrl+o": "composer.runtimePicker.toggle",
    "ctrl+shift+m": "composer.modelPicker.toggle",
    "ctrl+shift+e": "composer.effortPicker.toggle",
    "ctrl+g": "composer.editor.open",
    "ctrl+p": "space.focus",
    escape: "composer.escape",
    return: "composer.submit",
  },
  fileEdit: { escape: "files.editor.done" },
  sectionInput: { escape: "section.input.cancel" },
  sectionConfirm: { y: "section.confirm.yes", "n, escape": "section.confirm.no" },
  panel: {
    up: "rightPanel.previous",
    down: "rightPanel.next",
    return: "rightPanel.activate",
    "escape, ctrl+p": "rightPanel.blur",
    "ctrl+l": "rightPanel.toggle",
    x: "git.log.dismiss",
  },
  agents: {
    "up, k": "agents.previous",
    "down, j": "agents.next",
    return: "agents.open",
    c: "agents.stop",
    u: "agents.parent",
    "ctrl+l": "rightPanel.toggle",
    "escape, ctrl+p": "rightPanel.blur",
  },
  commit: {
    escape: "git.commit.cancel",
    "ctrl+p": "rightPanel.blur",
    tab: "git.commit.generate",
    "ctrl+f": "git.commit.files",
  },
  project: {
    up: "project.add.previous",
    down: "project.add.next",
    tab: "project.add.toggleFocus",
    return: "project.add.activate",
    "ctrl+return": "project.add.action",
    escape: "project.add.back",
  },
  /** The bar that finds text in the open thread; other keys go to its field. */
  find: {
    "return, down": "thread.find.next",
    "up, shift+return": "thread.find.previous",
    escape: "thread.find.close",
    pageup: "timeline.pageUp",
    pagedown: "timeline.pageDown",
    "ctrl+k": "palette.open",
  },
  filter: {
    up: "thread.previous",
    down: "thread.next",
    return: "sidebar.filter.commit",
    escape: "sidebar.filter.cancel",
  },
  /**
   * The thread list with the keys (`Keymap { name: "list" }`, so a keymap.json
   * "list" section overrides it). Its actions are the list's own names; one
   * chord per entry so a `"j": null` override frees just that key.
   */
  list: {
    j: "next",
    down: "next",
    k: "previous",
    up: "previous",
    left: "out",
    right: "in",
    m: "menu",
    escape: "leave",
  },
} satisfies Record<string, KeymapLayer>;

/** Every chord the layers bind, split into single chords ("up, k" → "up", "k"). */
export function boundChords(layers: Record<string, KeymapLayer> = KEYMAP_LAYERS): string[] {
  const chords = new Set<string>();
  for (const layer of Object.values(layers)) {
    for (const chord of Object.keys(layer)) {
      for (const part of chord.split(",")) chords.add(part.trim());
    }
  }
  return [...chords];
}

/** "up, k" → "up", "k"; the comma key itself is spelled "comma". */
export const splitChords = (chords: string): string[] =>
  chords
    .replace(/\+,/g, "+comma")
    .split(",")
    .map((part) => part.trim());

const KEY_NAMES: Record<string, string> = {
  esc: "escape",
  enter: "return",
  pgup: "pageup",
  pgdn: "pagedown",
  del: "delete",
  ",": "comma",
};
const MODIFIERS = ["ctrl", "alt", "shift"];

/** "Ctrl+T" or "^t" as a Keymap chord ("ctrl+t"); null when it names no key. */
export function normalizeChord(text: string): string | null {
  const spelled = text.trim().toLowerCase().replace(/^\^/, "ctrl+").replace(/\s+/g, "");
  if (spelled === "") return null;
  const parts = spelled.split("+");
  const key = parts.pop() ?? "";
  if (key === "" || MODIFIERS.includes(key)) return null;
  const modifiers = parts.map((part) =>
    part === "control" ? "ctrl" : part === "meta" ? "alt" : part,
  );
  if (modifiers.some((part) => !MODIFIERS.includes(part))) return null;
  return [...MODIFIERS.filter((part) => modifiers.includes(part)), KEY_NAMES[key] ?? key].join("+");
}

/** The names on the keys, where a capital first letter is not enough. */
const KEY_LABELS: Record<string, string> = {
  pageup: "PageUp",
  pagedown: "PageDown",
  comma: ",",
  plus: "+",
};

/** A chord as the client spells it for the user: "ctrl+shift+m" → "Ctrl+Shift+M". */
export function chordLabel(chords: string): string {
  return splitChords(chords)
    .map((chord) =>
      chord
        .split("+")
        .map((part) =>
          part.length === 1
            ? part.toUpperCase()
            : (KEY_LABELS[part] ?? part[0]!.toUpperCase() + part.slice(1)),
        )
        .join("+"),
    )
    .join(" / ");
}

// The reference group that documents each mode's chords first.
const MODE_GROUP: Record<string, string> = {
  terminal: "Terminal",
  panel: "Source control",
  agents: "Agents",
  commit: "Source control",
  compose: "Conversation",
  newThread: "Conversation",
  userInput: "Conversation",
  pagePrompt: "Conversation",
  find: "Conversation",
};

/** What the reference says a chord does in `mode`; the action's name when it is undocumented. */
export function describeChord(chords: string, action: string, mode: string): string {
  const first = splitChords(chords)[0]!;
  const preferred = MODE_GROUP[mode] ?? OVERLAYS;
  const ordered = [
    ...KEYBINDING_GROUPS.filter((group) => group.title === preferred),
    ...KEYBINDING_GROUPS.filter((group) => group.title === "Global"),
    ...KEYBINDING_GROUPS.filter((group) => group.title !== preferred && group.title !== "Global"),
  ];
  const named = ordered
    .flatMap((group) => group.bindings)
    .find((candidate) => candidate.actions?.includes(action));
  if (named) return named.description;
  for (const group of ordered) {
    const binding = group.bindings.find(
      (candidate) =>
        candidate.chords?.includes(first) &&
        (candidate.mode === undefined || candidate.mode === mode),
    );
    if (binding) return binding.description;
  }
  return action;
}

/** What runs by a key only once the user gives it one, in the words of its palette command. */
const WITHOUT_A_KEY: Record<string, string> = {
  "sidebar.toggle": "Show or hide the sidebar",
  "terminal.new": "New terminal",
  "terminal.close": "Close the terminal",
  "rightPanel.close": "Close the right panel",
  "diff.all": "Show the thread's changes",
  "theme.pick": "Choose the theme",
  "composer.workspacePicker.toggle": "Where a new thread works",
  "composer.branchPicker.toggle": "Choose the branch",
  "composer.increaseEffort": "Raise the effort",
  "composer.decreaseEffort": "Lower the effort",
  "thread.settle": "Settle the thread",
  "thread.settle.undo": "Undo settling",
};

/** What the reference says `action` does in `mode`, by the chord it has by default. */
export function describeAction(action: string, mode: string): string {
  const layers: Record<string, KeymapLayer> = KEYMAP_LAYERS;
  for (const layer of [layers[mode] ?? {}, layers.global ?? {}]) {
    const chord = Object.keys(layer).find((candidate) => layer[candidate] === action);
    if (chord !== undefined) return describeChord(chord, action, mode);
  }
  return (
    LEADER_ACTIONS.find((entry) => entry.action === action)?.title ??
    WITHOUT_A_KEY[action] ??
    action
  );
}

/**
 * Give `action` the chord `chord` in every layer that binds it, in place of
 * the chords it had there. Other actions on those old chords keep them.
 */
export function rebindLayers(
  layers: Record<string, KeymapLayer>,
  action: string,
  chord: string,
): Record<string, KeymapLayer> {
  return Object.fromEntries(
    Object.entries(layers).map(([name, layer]) => {
      const others = Object.entries(layer).filter(([, candidate]) => candidate !== action);
      return others.length === Object.keys(layer).length
        ? [name, layer]
        : [name, { ...Object.fromEntries(others), [chord]: action }];
    }),
  );
}

/** keymap.json's section for the keys given in the client: action → chord. */
const REBOUND = "rebound";

/** A section of keymap.json (for a named keymap, or `rebound`), not a binding. */
const isSection = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !("action" in value);

/** True when some layer binds `action` without a keymap.json. */
const boundByDefault = (action: string) =>
  Object.values(KEYMAP_LAYERS).some((layer) => Object.values(layer).includes(action as never));

/** True when a mode's built-in keys run `action` (the thread list has its own names). */
export const boundInLayers = (action: string): boolean =>
  Object.entries<KeymapLayer>(KEYMAP_LAYERS).some(
    ([mode, layer]) => mode !== "list" && Object.values(layer).includes(action),
  );

const reboundIn = (file: Record<string, unknown>): Array<[action: string, chord: string]> => {
  const rebound = file[REBOUND];
  return Object.entries(isSection(rebound) ? rebound : {}).flatMap(([action, text]) => {
    const chord = typeof text === "string" ? normalizeChord(text) : null;
    return chord === null ? [] : [[action, chord] as [string, string]];
  });
};

/** True when keymap.json gives `chord` to an action, or takes it from every one. */
export const boundInFile = (file: Record<string, unknown>, chord: string): boolean =>
  chordsIn(file).has(chord) || reboundIn(file).some(([, moved]) => moved === chord);

/** True when the user gave `action` a key in the client (rebindFile: where that is kept). */
export const movedInFile = (file: Record<string, unknown>, action: string): boolean =>
  reboundIn(file).some(([moved]) => moved === action) ||
  (!boundByDefault(action) && Object.values(file).some((value) => actionOf(value) === action));

/** The chords of keymap.json's top-level entries. */
const chordsIn = (file: Record<string, unknown>): Set<string> =>
  new Set(
    Object.entries(file)
      .filter(([, value]) => !isSection(value))
      .flatMap(([chords]) => splitChords(chords).map((chord) => normalizeChord(chord) ?? chord)),
  );

/** What `held` has that `file` does not, or has otherwise. */
const changedFrom = (held: Record<string, unknown>, file: Record<string, unknown>) =>
  Object.fromEntries(Object.entries(held).filter(([key, value]) => file[key] !== value));

/**
 * The built-in layers with the keys keymap.json's `rebound` section moved, for an engine
 * that was started with `held` and still binds its top-level entries. `file` is keymap.json
 * as it is now.
 */
export function reboundLayers(
  file: Record<string, unknown> = {},
  held: Record<string, unknown> = file,
): Record<string, KeymapLayer> {
  const gone = changedFrom(held, file);
  const taken = chordsIn(gone);
  let layers = builtInLayers(gone);
  for (const [action, chord] of reboundIn(file)) {
    // An entry the engine still holds on this chord would drop or take a binding spelled
    // the same way; a repeated chord is one it does not know.
    layers = rebindLayers(layers, action, taken.has(chord) ? `${chord}, ${chord}` : chord);
  }
  return layers;
}

/**
 * `layers` with the top-level entries keymap.json got since the engine was started with
 * `held`: in every mode, as the engine puts the ones it knows.
 */
export function withAddedKeys(
  layers: Record<string, KeymapLayer>,
  file: Record<string, unknown>,
  held: Record<string, unknown>,
): Record<string, KeymapLayer> {
  const added = Object.entries(changedFrom(file, held)).filter(([, value]) => !isSection(value));
  if (added.length === 0) return layers;
  const taken = chordsIn(changedFrom(held, file));
  return Object.fromEntries(
    Object.entries(layers).map(([name, layer]) => {
      // The thread list takes its own section of the file, never a top-level entry.
      if (name === "list") return [name, layer];
      let next: Record<string, string> = { ...layer };
      for (const [chords, value] of added) {
        const id = chordIdOnce(chords);
        next = Object.fromEntries(
          Object.entries(next).filter(([bound]) => chordIdOnce(bound) !== id),
        );
        const action = actionOf(value);
        if (typeof action !== "string") continue;
        const first = splitChords(chords)[0]!;
        next[
          splitChords(chords).some((chord) => taken.has(chord)) ? `${chords}, ${first}` : chords
        ] = action;
      }
      return [name, next];
    }),
  );
}

/**
 * keymap.json after the user gives `action` the key `chord` in the client. A
 * default command is recorded under `rebound`, which frees its old keys for that
 * command alone (a top-level null would take them from every command). One the
 * file alone binds stays a top-level entry.
 */
export function rebindFile(
  file: Record<string, unknown>,
  action: string,
  chord: string,
): Record<string, unknown> {
  const next: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(file)) {
    if (isSection(value)) {
      next[key] = value;
      continue;
    }
    if (actionOf(value) === action) continue;
    const parts = splitChords(key);
    const rest = parts.filter((part) => normalizeChord(part) !== chord);
    if (rest.length === parts.length) next[key] = value;
    else if (rest.length > 0) next[rest.join(", ")] = value;
  }
  if (!boundByDefault(action)) {
    next[chord] = action;
    return next;
  }
  const rebound = isSection(next[REBOUND]) ? next[REBOUND] : {};
  // Deleted first so the latest move is applied last at the next start.
  const { [action]: _moved, ...others } = rebound;
  next[REBOUND] = { ...others, [action]: chord };
  return next;
}

const chordId = (chords: string) =>
  splitChords(chords)
    .map((chord) => normalizeChord(chord) ?? chord)
    .join(",");

/** The chords of an entry however often it spells them. */
const chordIdOnce = (chords: string) => [...new Set(chordId(chords).split(","))].join(",");

/**
 * The built-in layers for an engine that still holds `held` (keymap.json as the client
 * was started with it): a chord one of its entries took is spelled twice, which that
 * entry does not match, so the built-in binding is live beside it.
 */
export function builtInLayers(held: Record<string, unknown>): Record<string, KeymapLayer> {
  return Object.fromEntries(
    Object.entries<KeymapLayer>(KEYMAP_LAYERS).map(([name, layer]) => {
      const taken = new Set(Object.keys(overridesOf(held, name)).map(chordId));
      return [
        name,
        Object.fromEntries(
          Object.entries(layer).map(([chords, action]) => [
            taken.has(chordId(chords)) ? `${chords}, ${splitChords(chords)[0]!}` : chords,
            action,
          ]),
        ),
      ];
    }),
  );
}

/** keymap.json's entries for the layer `name`: the thread list has a section, the rest share the top level. */
function overridesOf(file: Record<string, unknown>, name: string): Record<string, unknown> {
  const section = file.list;
  if (name === "list") return isSection(section) ? section : {};
  return Object.fromEntries(Object.entries(file).filter(([, value]) => !isSection(value)));
}

/**
 * The "mode chord action" triples of `held` (what the engine was started with) that
 * neither `layers` nor keymap.json as it now is bind in that mode: ShellKeymap lets
 * those keys through.
 */
export function retiredKeys(
  held: Record<string, unknown>,
  layers: Record<string, KeymapLayer>,
  overrides: Record<string, unknown>,
): string[] {
  const pairsIn = (name: string, file: Record<string, unknown>, layer: KeymapLayer) =>
    mergedLayer(layer, overridesOf(file, name)).flatMap(([chords, action]) =>
      splitChords(chords).map((chord) => `${chord} ${action}`),
    );
  return Object.keys(layers).flatMap((mode) => {
    const under = mode === "terminal" ? [] : ["global"];
    const live = new Set(
      [mode, ...under].flatMap((name) => pairsIn(name, overrides, layers[name] ?? {})),
    );
    return [mode, ...under]
      .flatMap((name) => pairsIn(name, held, {}))
      .filter((pair) => !live.has(pair))
      .map((pair) => `${mode} ${pair}`);
  });
}

/** True when keymap.json holds a key of the user's: a binding, or one in a section. */
export const hasOverrides = (file: Record<string, unknown>): boolean =>
  Object.values(file).some((value) => !isSection(value) || Object.keys(value).length > 0);

/** A binding's action: the plain form, or the object form that also describes it. */
const actionOf = (value: unknown): unknown =>
  value && typeof value === "object" && "action" in value ? value.action : value;

/**
 * A layer as the engine reads it: `overrides` (keymap.json's entries, merged into
 * every unnamed Keymap) over its own bindings; a null action unbinds the chord.
 */
export function mergedLayer(
  layer: KeymapLayer,
  overrides: Record<string, unknown> | undefined,
): Array<[chords: string, action: string]> {
  const merged = new Map(
    Object.entries(layer).map(([chords, bound]) => [chordId(chords), bound as unknown]),
  );
  for (const [chords, value] of Object.entries(overrides ?? {})) {
    // A section for a named keymap, not a binding.
    if (isSection(value)) continue;
    merged.set(chordId(chords), value);
  }
  // A chord spelled twice for the engine is still one binding.
  const seen = new Set<string>();
  return [...merged].flatMap(([chords, value]): Array<[string, string]> => {
    const action = actionOf(value);
    if (typeof action !== "string") return [];
    const once = chordIdOnce(chords);
    const pair = `${once} ${action}`;
    if (seen.has(pair)) return [];
    seen.add(pair);
    return [[once, action]];
  });
}

/**
 * The first chord that runs `action` in `mode` once `overrides` sit over the
 * live `layers`; null when none does. ShellKeymap keeps the global layer under
 * every mode but the terminal drawer.
 */
export function effectiveChord(
  layers: Record<string, KeymapLayer>,
  overrides: Record<string, unknown> | undefined,
  mode: string,
  action: string,
): string | null {
  const own = mergedLayer(layers[mode] ?? {}, overrides);
  for (const [chords, bound] of own) if (bound === action) return splitChords(chords)[0]!;
  if (mode === "terminal") return null;
  // A chord the mode gives another action never gets to the global layer.
  const taken = new Set(
    own.flatMap(([chords, bound]) => (PASSES_ON.test(bound) ? [] : splitChords(chords))),
  );
  for (const [chords, bound] of mergedLayer(layers.global ?? {}, overrides)) {
    const free = bound === action && splitChords(chords).find((chord) => !taken.has(chord));
    if (free) return free;
  }
  return null;
}

/** What the host declines when it does not apply: the key goes on to the global layer. */
const PASSES_ON = /^(approval\.|terminal\.focus$)/;

const HINT_KEYS: Record<string, string> = {
  Up: "↑",
  Down: "↓",
  Left: "←",
  Right: "→",
  Escape: "Esc",
  Return: "Enter",
};

/** A chord as a key hint spells it: "ctrl+k" → "^K", "alt+up" → "Alt+↑", "f2" → "F2". */
export function chordHint(chord: string): string {
  return chordLabel(chord)
    .split("+")
    .map((part) => HINT_KEYS[part] ?? part)
    .join("+")
    .replace(/^Ctrl\+Shift\+/, "^⇧")
    .replace(/^Ctrl\+/, "^");
}

/**
 * The key to name for an action right now, or null when none runs it: its chord
 * in `mode` (the prompt's by default), else the leader and the letter after it.
 * `chordOnly` leaves the leader out.
 */
export type KeyNameOf = (action: string, mode?: string, chordOnly?: boolean) => string | null;

export function keyNameOf(
  layers: () => Record<string, KeymapLayer>,
  overrides?: Record<string, unknown>,
): KeyNameOf {
  const named = (
    current: Record<string, KeymapLayer>,
    action: string,
    mode: string,
    chordOnly: boolean,
  ): string | null => {
    const direct = effectiveChord(current, overrides, mode, action);
    if (direct !== null) return chordHint(direct);
    const entry = LEADER_ACTIONS.find((candidate) => candidate.action === action);
    if (!entry || chordOnly || mode === "terminal") return null;
    const leader = effectiveChord(current, overrides, mode, "leader.open");
    const then = effectiveChord(current, overrides, "leader", `leader.run.${entry.key}`);
    if (leader === null || then === null) return null;
    // The letter after the leader is typed as it is, not as a chord's capital.
    return `${chordHint(leader)} ${then.length === 1 ? then : chordHint(then)}`;
  };
  // A redraw asks for dozens of names, and naming one merges whole layers: each
  // is worked out once, until a rebind publishes other layers.
  let known: Record<string, KeymapLayer> | null = null;
  const names = new Map<string, string | null>();
  return (action, mode = "compose", chordOnly = false) => {
    const current = layers();
    if (current !== known) {
      known = current;
      names.clear();
    }
    const asked = `${mode} ${action} ${chordOnly}`;
    let name = names.get(asked);
    if (name === undefined) {
      name = named(current, action, mode, chordOnly);
      names.set(asked, name);
    }
    return name;
  };
}

/** A key hint with its control spelled out, where there is room: "^Enter" → "Ctrl+Enter". */
export const spelledOut = (key: string | null): string | null =>
  key?.replace(/^\^/, "Ctrl+") ?? null;

/** The keys of a keymap nobody has changed. */
export const DEFAULT_KEY_NAMES: KeyNameOf = keyNameOf(() => KEYMAP_LAYERS);

/** Two keys that go together: "Alt+↑" and "Alt+↓" → "Alt+↑/↓", "^A" and "^R" → "^A/^R". */
export function keyPair(first: string | null, second: string | null): string | null {
  if (first === null || second === null) return first ?? second;
  const prefix = first.slice(0, first.lastIndexOf("+") + 1);
  return prefix !== "" && second.startsWith(prefix)
    ? `${first}/${second.slice(prefix.length)}`
    : `${first}/${second}`;
}

/** `text` with the key before it ("^N new"), or nothing when the action has no key. */
export const keyed = (key: string | null, text: string): string[] =>
  key === null ? [] : [`${key} ${text}`];

/** The layers whose chords each reference group lists. */
const GROUP_MODES: Record<string, ReadonlyArray<string>> = {
  Global: ["global", "compose", "leader"],
  Conversation: ["compose", "userInput"],
  Terminal: ["terminal"],
  "Source control": ["panel", "commit"],
  Agents: ["agents", "global", "compose", "leader"],
};

/**
 * The reference as it reads now: an entry whose chords still do what they did
 * keeps its own spelling; one that was moved or unbound names the keys its
 * actions have, or "unbound".
 */
export function liveGroups(
  layers: Record<string, KeymapLayer>,
  overrides: Record<string, unknown> | undefined,
): ReadonlyArray<KeyBindingGroup> {
  const keyName = keyNameOf(() => layers, overrides);
  const boundIn = (mode: string, chord: string, bindings: Array<[string, string]>) =>
    bindings.find(([chords]) => splitChords(chords).includes(chord))?.[1];
  const currentLeaderLine = () => {
    const then = mergedLayer(layers.leader ?? {}, overrides);
    return leaderLine(
      LEADER_ACTIONS.map((entry) => {
        const chord = then.find(([, action]) => action === `leader.run.${entry.key}`)?.[0];
        const first = chord === undefined ? undefined : splitChords(chord)[0]!;
        return [first && (first.length === 1 ? first : chordLabel(first)), entry.short];
      }),
    );
  };
  return KEYBINDING_GROUPS.map((group) => {
    const groupModes = GROUP_MODES[group.title] ?? Object.keys(KEYMAP_LAYERS);
    return {
      title: group.title,
      bindings: group.bindings.map((binding) => {
        const modes = binding.mode === undefined ? groupModes : [binding.mode];
        let moved = false;
        const keys = (binding.chords ?? []).flatMap((chord) => {
          for (const mode of modes) {
            const standard = KEYMAP_LAYERS[mode as keyof typeof KEYMAP_LAYERS] as KeymapLayer;
            const action = boundIn(mode, chord, Object.entries(standard));
            if (action === undefined) continue;
            const now = boundIn(mode, chord, mergedLayer(layers[mode] ?? {}, overrides));
            if (now === action) return [chordHint(chord)];
            moved = true;
            const key = keyName(action, mode === "leader" || mode === "global" ? "compose" : mode);
            return key === null ? [] : [key];
          }
          return [];
        });
        const read = binding.leader ? { ...binding, description: currentLeaderLine() } : binding;
        if (!moved) return read;
        return { ...read, keys: [...new Set(keys)].join(" · ") || "unbound" };
      }),
    };
  });
}

/**
 * A one-row key hint: `parts` joined with " · " in their order, the lowest
 * `rank` dropped first until the row fits `room` cells (clipped keys read wrong).
 */
export function fitHint(
  parts: ReadonlyArray<{ readonly text: string; readonly rank: number }>,
  room: number,
): string {
  const joined = (list: typeof parts) => list.map((part) => part.text).join(" · ");
  let kept = parts;
  while (kept.length > 0 && [...joined(kept)].length > room) {
    const lowest = kept.reduce((least, part) => (part.rank < least.rank ? part : least));
    kept = kept.filter((part) => part !== lowest);
  }
  return joined(kept);
}

/**
 * Check a user's keymap.json (chord → action, null unbinds). Two entries
 * that spell the same chord for different actions ("ctrl+t" and "Ctrl+T")
 * conflict: JSON would let the later one win silently, so both are dropped
 * (each action keeps its default chord) and the conflict is reported.
 * Sections for named keymaps (`{ "list": { … } }`) pass through.
 */
export function resolveKeymapFile(file: Record<string, unknown>): {
  readonly keymap: Record<string, unknown>;
  readonly conflicts: string[];
} {
  const actionsByChord = new Map<string, Set<string>>();
  const chordsOf = (key: string) => splitChords(key).map((part) => normalizeChord(part) ?? part);
  for (const [key, value] of Object.entries(file)) {
    if (typeof value !== "string") continue;
    for (const chord of chordsOf(key)) {
      actionsByChord.set(chord, (actionsByChord.get(chord) ?? new Set()).add(value));
    }
  }
  const contested = [...actionsByChord].filter(([, actions]) => actions.size > 1);
  const keymap: Record<string, unknown> = {};
  const unknown: string[] = [];
  for (const [key, value] of Object.entries(file)) {
    if (typeof value !== "string" && value !== null) {
      keymap[key] = value;
      continue;
    }
    // A modifier no terminal reports would bind a key that can never be pressed.
    const stranger = splitChords(key)
      .flatMap((chord) => chord.toLowerCase().replace(/\s+/g, "").split("+").slice(0, -1))
      .find((modifier) => modifier !== "" && !KEYMAP_FILE_MODIFIERS.has(modifier));
    if (stranger !== undefined) {
      unknown.push(
        `keymap.json: unknown modifier "${stranger}" in "${key}"; the binding is skipped`,
      );
      continue;
    }
    // Spelled the engine's way ("ctrl+t"), so "Ctrl+T" binds too.
    const chords = chordsOf(key);
    if (chords.some((chord) => contested.some(([taken]) => taken === chord))) continue;
    keymap[chords.join(", ")] = value;
  }
  return {
    keymap,
    conflicts: [
      ...unknown,
      ...contested.map(
        ([chord, actions]) =>
          `keymap.json binds ${chordLabel(chord)} to ${[...actions]
            .map((action) => `"${action}"`)
            .join(" and ")}; neither is applied`,
      ),
    ],
  };
}

/** The modifiers a keymap.json chord may name, in any of their spellings. */
const KEYMAP_FILE_MODIFIERS = new Set([
  "ctrl",
  "control",
  "alt",
  "option",
  "meta",
  "shift",
  "cmd",
  "command",
  "super",
  "win",
]);

/** How the terminal lines up with the web app's keybindings (the parity table). */
export interface KeymapParityRow {
  readonly action: string;
  readonly webKeys: string;
  /** The terminal chords, as the reference shows them. */
  readonly keys: string;
  /** The host action the chords dispatch. */
  readonly hostAction: string;
  readonly chords: ReadonlyArray<string>;
  readonly status: "aligned" | "divergent";
}

export const KEYMAP_PARITY: ReadonlyArray<KeymapParityRow> = [
  {
    action: "plan/build toggle",
    webKeys: "Shift+Tab",
    keys: "Shift+Tab or Ctrl+B",
    hostAction: "composer.interactionMode.toggle",
    chords: ["shift+tab", "ctrl+b"],
    status: "aligned",
  },
  {
    action: "new thread",
    webKeys: "Cmd/Ctrl+N",
    keys: "Ctrl+N",
    hostAction: "thread.new",
    chords: ["ctrl+n"],
    status: "aligned",
  },
  {
    action: "toggle terminal",
    webKeys: "Ctrl+`",
    keys: "Ctrl+E",
    hostAction: "terminal.toggle",
    chords: ["ctrl+e"],
    status: "aligned",
  },
  {
    action: "command palette",
    webKeys: "Cmd/Ctrl+K",
    keys: "Ctrl+K",
    hostAction: "palette.open",
    chords: ["ctrl+k"],
    status: "aligned",
  },
  {
    action: "filter / search",
    webKeys: "Cmd/Ctrl+F",
    keys: "Ctrl+F",
    hostAction: "sidebar.filter.focus",
    chords: ["ctrl+f"],
    status: "aligned",
  },
  {
    action: "source-control panel",
    webKeys: "a visible surface",
    keys: "Ctrl+L",
    hostAction: "rightPanel.toggle",
    chords: ["ctrl+l"],
    status: "aligned",
  },
  {
    action: "thread next/prev",
    webKeys: "Cmd/Ctrl+[ and ]",
    keys: "Alt+Up and Alt+Down",
    hostAction: "thread.next",
    chords: ["alt+down", "alt+up"],
    status: "aligned",
  },
  {
    action: "thread jump 1-9",
    webKeys: "Cmd/Ctrl+1 to 9",
    keys: "Alt+1 to Alt+9",
    hostAction: "thread.jump.1",
    chords: ["alt+1", "alt+9"],
    status: "aligned",
  },
  {
    action: "copy thread",
    webKeys: "Cmd/Ctrl+Shift+C",
    // Terminals keep Ctrl+Shift+C for their own copy, or send it as ^C.
    keys: "Alt+C",
    hostAction: "thread.copyReference",
    chords: ["alt+c"],
    status: "divergent",
  },
];
