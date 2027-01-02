# TUI host

`createHost` is the app side of the QML shell: `store.ts` owns data and
server subscriptions, the host adds view state (mode, size, collapse) and
publishes both as `Shell.state` keys. Bricks in `apps/tui/qml` only read
keys and call `Shell.dispatch(action, payload)`.

Keys published today: `sidebar`, `layout`, `theme`, `notifications` (the
desktop shell's contract names, extended for the terminal), `mode`, `status`,
`size`, `page`, `contextMenu`, `overlay`, `composer`, `select` and
`newThread` (`composerState.ts`), `palette` (`paletteState.ts`), `statusRow`
(`statusState.ts`), `clock`,
`git`, `settings`, `paneScroll`, `terminal`, `files`, `addProject`,
`settingsSection`, `updateNotice`,
`keybindings` (`src/keymap.ts`: the chord layers per mode, the reference
groups and the web parity table), `projectActionKeys` (the MC's `script.<id>.run` shortcuts as chords, live in the prompt), `plugins`, `problems`, `connection` (see
"Plugins, problems and connection"), `graphics`, and the open thread's keys
from `threadView.ts` (below).

- `sidebar` adds each row's painted `lines` (an active thread is a four-line
  card, as in the OpenTUI client), the list viewport (`lines`, `listRows`,
  `scrollTop`, counted in lines; `sidebar.scroll` moves it without following
  the selection), `scopeLabel`/`scopeLine` for the project row, and a `draft`
  row while a new-thread draft holds text or an image (an empty one is not listed). Section rows toggle their shelf; the
  "more" row pages the settled shelf.
- `layout` adds the extension slots a shell fills: `rightPanel`
  (`visible`, `focused`, `kind`, `asMain`, `width`;
  `ShellWindow.rightPanelComponent`, which loads only while visible)
  and `drawer` (`open`, `rows`; `ShellWindow.drawerComponent`), plus the
  capped content column (`contentWidth`, `contentOffset`) and the prompt's
  `editorRows` / `popoverRows`.
- `page` has `kind: "draft"` while a new-thread draft with a project is open.
- `statusRow` is the main column's bottom row as the OpenTUI client draws it:
  the key hints for what has the keys (`hint`) cut to leave the status glyph
  and message (`label`, up to 32 cells, `kind` for its colour) their room. It
  follows the keys it is built from (`layout`, `threadHints`, `status`, ...).
  An error stays pinned (`statusError`, `statusLog.ts`) until the user
  dismisses it (`status.dismiss`: a click on it, or the palette) or a newer
  error replaces it; a message that follows shows beside it (`pinned`, then
  `label`), and a replacing "statusbar" plugin gives way (`errorPinned`).
  `status.history` lists the last errors in a picker that shows the highlighted
  one whole (`select.detail`); choosing one copies it.
- `contextMenu` (null when closed): the thread menu's `threadKey` (null for a project folder's menu), position,
  size, `rows` (items and separators) and highlighted index. Opening it never
  changes which thread is open.
- `graphics.inlineImages`: the host's one inline-image decision, fixed at
  start (`HostOptions.inlineImages`, from `detectInlineImageTransport` in
  `src/terminalGraphics.ts`). `"direct"` for a terminal known to draw Kitty
  graphics (Ghostty, Kitty, WezTerm, Konsole), `"tmux"` inside tmux when tmux's
  global environment names such a terminal (drawn through passthrough), null
  otherwise. There is no probing: an unknown terminal gets no previews, only
  the attachment's label and link line. Only when it is set does the timeline
  load previews (`attachmentPreviews.ts`) and add image lines.
- `overlay` (null when closed): `rename` or `confirmDelete` for a thread.
- `palette`: `open`, `query`, the filtered `commands`, highlighted `index`, and
  `submenu`, the command whose options are listed (`""` at the root).
- `threadFind` (null when closed; `threadFind.ts`): the find bar's `count`
  ("3/12"), its `error`, and `seq`, which empties the field when it changes.
  The MC finds the text in the whole thread; `threadView.ts` loads and marks
  the match it names (`findText.ts`).
- `composer`: the prompt of the open thread or the new-thread draft (text,
  attachments, model, effort, modes, `rows`); `select` is its one open picker.
  Files upload as soon as they are attached. `outbox.ts` is the pure machine that
  decides when they upload again, when a message that waits for them goes, and what
  comes back to the draft; `uploads.ts` carries out what it says.
- `newThread` (null when closed): the draft's project, workspace mode,
  branch, worktree, refs and `pending`. Its first message is the composer's
  text; `composer.submit` starts the thread.
- `paneScroll` (`{pane, seq, by}`): PgUp/PgDn for a pane that scrolls itself
  (`settings`, `diff`); the brick scrolls when `seq` changes.
- `clock.refreshInMs`: when the list next needs a redraw (a minute, the next
  snooze wake, or a second while a row on screen counts seconds);
  `ShellWindow` dispatches `clock.tick` then.

A thread's state has one source, `resolveThreadStatus` in `src/theme.ts`: its
row, its project and the open thread read it there. What the user has seen is
the MC's `lastVisitedAt`, told by `visits.ts`, so Done, Failed and Woke clear
on every device.

Actions, by area (payloads use `key` / `projectKey` from `sidebarState.ts`):

| Area        | Actions                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Thread list | `thread.open`, `thread.next`, `thread.previous`, `thread.jump {index}`, `sidebar.toggle`, `sidebar.filter.focus/set/commit/cancel`, `sidebar.list.focus/blur/next/previous`, `sidebar.list.in/out/menu` (project folders), `sidebar.folder.toggle {key}`, `projectFolders.toggle`, `projectOrder.pick`, `projectOrder.set {order}`, `sidebar.section.toggle {section}`, `sidebar.more`, `sidebar.scope {projectKey}` (one project, or all; `{projectKeys}` for several), `sidebar.scopePicker.toggle` (`select.toggle` adds or removes the highlighted project)                                                                                         |
| Thread rows | `thread.menu {key, x, y}`, `project.folder.menu {key, x, y}`, `thread.rename {key, title?}`, `thread.title.regenerate {key}`, `thread.titles.regenerate` (asks for which), `thread.mergeBack {key}` (asks), `thread.relatives {key}` (picks one linked to it), `thread.archive`, `thread.unarchive`, `thread.delete` (asks), `thread.delete.confirm`, `thread.settle`, `thread.settle.undo` (the one settled last), `thread.unsettle`, `thread.auto-settle.set {key, enabled}`, `thread.snooze` (asks until when), `thread.unsnooze`, `thread.wokeDismiss`, `thread.markUnread`, `thread.copy {key, what: path \| branch \| link \| id}`, `thread.stop` |
| Menus       | `contextMenu.move {delta}`, `contextMenu.select {index?}`, `overlay.cancel`, `palette.open/close/back/submenu.leave/query.set/next/previous/run {index? id?}`, `select.pin` and `palette.pin` (the highlighted project)                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| Find        | `thread.find.open`, `thread.find.type {text}`, `thread.find.next/previous`, `thread.find.close`, `thread.title.menu` (the open thread's menu, with Find in thread first)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| Composer    | `composer.text.set {text}`, `composer.submit`, `composer.escape`, `composer.paste`, `composer.attach {path?}` (asks for the path without one), `composer.attachment.remove/retry {id?}`, `composer.outgoing.takeBack {id?}`, `composer.history.previous/next`, `composer.grow/shrink`, `composer.*Picker.toggle`, `composer.editor.open`, `select.*`, `composer.focus`                                                                                                                                                                                                                                                                                  |
| New thread  | `thread.new {projectKey?}`, `newThread.workspaceMode {mode}`, `newThread.branch {name}`, `newThread.submit {message?}`, `newThread.cancel`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| Layout      | `rightPanel.toggle/open {kind?}`, `rightPanel.focus/blur/close`, `terminal.*` (below), `layout.popover {rows}`, `clock.tick`, `app.quit` (or `quit`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| Plugins     | `plugins.refresh`, `plugin.remove {id}`, `plugin.load {file}`, `pluginTabs.select {key}` (`""` is the threads), `pluginTabs.leave`, `tabs.next/previous`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |

The palette (`paletteState.ts`) lists the composer's commands (new thread,
plan mode, workspace, model, effort, access, editor, "Implement plan"), then
"Show project <name>" / "Show all projects" (`sidebar.scope`), the selected
thread's actions, and `detailCommands.ts`
("View all changes", "Revert to checkpoint…", "Edit from a message…", "Show/Hide source-control
panel", "Settings"), then the entries of the files, add-project and terminal
controllers below ("Browse files", "Add project", "Show/Hide terminal", ...).

A command may carry `options`, the choices behind it ("New thread in...",
"Change theme"). A root search suggests up to three of them by name, and
"New thread in..." lists its own as a submenu: a search no option matches falls
back to the whole palette, Esc (`palette.back`) returns to it, and so does
Backspace on an empty search (`palette.submenu.leave`).

The source-control panel is the `rightPanel` kind `"sourceControl"`
(`RightPanel.qml`). `sourceControl.ts` publishes `git` and handles, with the
panel focused (`mode: "panel"`, or `"commit"` while a commit message is asked
for): `git.next`, `git.previous`, `git.select {index}`, `git.activate
{index?}`, `git.run {action, label?}`, `git.pull`, `git.openPr` (copies the PR
link), `git.commit {message}`, `git.commit.generate` (Tab in the commit prompt:
the MC's writer model writes the message), `git.commit.cancel`. An action that
would land on the default branch asks first, in the picker. `git.progress` is
the running action's stage and elapsed time, which move when the MC reports
something, never on a timer. `settings`
(`settingsState.ts`) is the settings page in place of the conversation:
`settings.open`, `settings.close` (`mode: "settings"`).

`settingsSection` (`settingsSections.ts`, null-like when `open` is false) is a
settings page the terminal can act on, in the conversation's place: scheduled
tasks, storage, background activity, diagnostics, the resource monitor, source
control tools, updates, usage, usage limits, usage hubs, flows, environments and
plugins (`sections/*.ts`, each opened by its palette entry, `section.open {id}`).
A page is rows: `rows` is the window that fits, each painted and marked
selected; `input` is the one-line field a row asks its value in, `confirm` the
yes / no question before something that cannot be undone. Modes `section`, `sectionInput` and `sectionConfirm`;
actions `section.previous/next/activate {id?}/back/close`,
`section.input.submit {text}/cancel` and `section.confirm.yes/no`. A section
only describes its page (`page()`); it never touches the selection or the keys.

The `flows` section (`sections/flows.ts`, also `^X o`, alias `flows.open`) is
the terminal's stand-in for the node canvas: the list, one flow's outline, a
node's settings and connections, and the MC's Mermaid picture of the graph. It
follows the `flows` stream and the open flow's `flow:<id>`
(`client-runtime/state/flows`) and offers only connections whose port types fit.

The `welcome` section (`sections/welcome.ts`) opens itself once, on a device that never
left it (`welcomeSetting.ts`), when the MC's first workspace snapshot holds no project and
no thread (`greet` in `host.ts`). What an agent needs run goes through `agentSetup.ts`: the terminal
drawer with a shell of its own in the place of the selected thread's.

The `projects` section (`sections/projects.ts`) is where a project is changed:
its workspace trust, where its new threads start and its actions (add, edit,
delete, import from `hal-c2.json`), through `client.updateProject`. Removing it
and the palette's run entries are the workspace feature's (`features/workspace.ts`); its
"Add or edit a project script…" opens this page. `project.action.run
{projectId, actionId}` is the one runner (palette, page, shortcut): an untrusted
project asks for trust first; otherwise it types an action's command into the
open thread's terminal (`terminal.runAction`: the active terminal, or a new one while that
runs something; one that stops when its thread settles always gets a terminal of its own), with `HAL_C2_PROJECT_ROOT` / `HAL_C2_WORKTREE_PATH` set.

Settings and plugin tabs reach machines other than the one the terminal is connected to
(the members of its cluster). The host keeps one list of them (`sections/shared.ts`
`createMachineList`), read again whenever the MC says the cluster changed and when a
connection comes up; plugin tabs and the open settings page follow it. Their calls go through `client.mcCall(method, payload, environmentId?)` by
the MC's wire method names and read its JSON undecoded (`src/settingsClient.ts`).
Projects and threads of other machines are not known here: the shell snapshot
holds this machine's only.

`updateNotice` (null when there is none) offers the update of a server that is
behind this app (`HostOptions.appVersion`), over the conversation, until the
user dismisses it for that version (`update.notice.dismiss`;
`HostOptions.dismissedUpdates` keeps the dismissals). The host also tells the
MC what is on screen (`clientActivity.ts`, `server.reportClientActivity` for
the open thread and its checkout), renewed every 30 seconds.

Nothing is approved that the last frame did not draw. Each text that asks for an
approval carries its `askKey` (thread, request and what it asks for), and
`drawnAsks.ts` keeps the ones a frame drew whole; approving looks there and
nowhere else. What is drawn follows the room there is: `Conversation.qml`
reports its pane's rows (`approval.room`), to which the host fits the panel
(`approvalPanel.ts`, `approvals.form`), and `Timeline.qml` which waiting calls'
rows are in view (`approval.rows`), so the panel says the one that is not.
Declining and stopping always work.

`composer.childRequest` (null when there is none) says that a subagent of the
open thread waits on the user. A question is named there and its button opens it
in `userInput` (`userInput.reopen`), answered on the subagent's thread; for
anything else the button opens that subagent (`thread.open`).

`composer.fallback` (null when there is none) says that a new thread starts on
its project's fallback model, as the project row's `newThreadFallback` tells it.
`composer.fallback.useDefault` picks the default for that thread, and
`composer.fallback.dismiss` hides the notice until that default's usage window
resets (`HostOptions.dismissedFallbacks` keeps the dismissals).

`composer.freshNotice` (null when there is none) says that the next message
starts a fresh session, after "/clear" on a thread whose MC reports
`threadFreshSessions`. `composer.fresh.dismiss`, or Esc on an empty prompt,
goes on in the current session instead.

The `connections` section (`sections/connections.ts`) lists who may reach this
machine: its pairing links and paired clients,
followed through `client.subscribeAuthAccess` and revoked with
`hal-c2.revokeClient` / `hal-c2.revokeOtherClients` / `hal-c2.revokePairingLink`.

`cluster` (`clusterState.ts`) is this machine's cluster as the MC reports
it (`cluster.status`, read again when settings or the palette open, and every
30 seconds while the settings overview is up), the last
invite, and `joining` while the one-line join prompt has the keys (`mode:
"join"`). Settings list it; the palette runs `cluster.invite {tailscale?}`
(copies the link), `cluster.join.open`, `cluster.join {link}`,
`cluster.join.cancel` and `cluster.remove {id}`.

Moving a thread to another machine of the cluster (`moveState.ts`) is offered
from the thread menu and the palette (`thread.move {key?}`) once the shell
spans more than one machine. It asks its questions (where to, stop the running
turn first, what stays behind, which project) in the composer's picker
(`Composer.pick`); the MC's message is the status.

Load balancing (`loadBalancingState.ts`) is offered once the shell spans more
than one machine that is switched on (`TuiMachine.off`): settings say whether it
is on and which machines are not at Normal. `settings.loadBalancing` (`b` in
settings) opens its page, `sections/loadBalancing.ts`, and the palette runs
`loadBalancing.set {enabled}` and, while it is on, `loadBalancing.preference
{id}` (a picker). Both write the home MC's settings document. A new thread's
first message asks that MC where to start (`placeNewThread` in
`../loadBalancing.ts`) unless the draft's branch or workspace was chosen by hand.

`threadView.ts` publishes the open thread's keys and handles their actions
(the timeline wraps at `layout.contentWidth`):

| Key                          | Actions                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| ---------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `timeline`, `timelineScroll` | `timeline.showOlder`, `timeline.showNewer`, `timeline.scroll {by, page, to}`, `timeline.showStart`, `timeline.workGroup.toggle`, `timeline.fold.toggle`, `reasoning.toggle {id}`, `timeline.turn.load`, `timeline.message.toggle`, `timeline.message.show {id}`, `timeline.files.toggleDir`, `timeline.files.toggleAll`, `timeline.copy {key, text, label}`, `timeline.code.run {command}`, `timeline.code.wrap {key}`, `timeline.code.wrapFocused`, `timeline.code.panLeft`, `timeline.code.panRight`, `timeline.code.pan {key, by}`, `timeline.tick`, `timeline.stamp {full}`, `timeline.reply.copy`, `link.open {url, browser?}` |
| `imageViewer`                | `image.open {id}`, `image.previous`, `image.next`, `image.close` (`mode: "imagePreview"`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| `approvals`                  | `approval.approve`, `approval.approveSession`, `approval.decline`, `approval.reply`, `approval.cancel`, `approval.next`, `approval.previous`, `approval.page {by}`                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `userInput`                  | `userInput.move`, `userInput.skip`, `userInput.toggle`, `userInput.answer.set`, `userInput.submit`, `userInput.defer`, `userInput.reopen`, and on a secret card `userInput.secret.paste {text}`, `userInput.signIn.open`, `userInput.reference`, `userInput.reference.set`, `userInput.card.show` (another waiting card)                                                                                                                                                                                                                                                                                                            |
| `threadHints`                | `plan.implement`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| `revert`                     | `checkpoint.revert.open`, `checkpoint.edit.open`, `checkpoint.edit.message {id}`, `checkpoint.edit.files`, `checkpoint.revert.move`, `checkpoint.revert.confirm`, `checkpoint.revert.cancel`                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| `diff`                       | `diff.open`, `diff.all`, `diff.toggleView`, `diff.next`, `diff.previous`, `diff.close`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `notifications`              | `notification.dismiss`, `notification.action`, `thread.alerts.toggleMute` (thread alerts from `notificationsState.ts`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |

A timeline line with `image` is an attachment preview (`columns` × `rows`
cells, encoded `source`); its link line reads the URL, "resolving link…" or
"link unavailable". Previews that failed (network error, over the byte limit)
and unavailable links are retried when the thread is shown again.
A file sent without words is a card (`sentAttachments.ts`): `attachment.open {id?}` reads its
start and shows it with `files.document {name, text? note? truncated?}`, `attachment.download
{id?}` writes it to the downloads folder. Both ask which one without an `id`, and nothing of a
file is fetched before.
A message of only images is copied as those images (`copiedImages.ts`): the clipboard holds
text, and `composer.paste` attaches them while that text is the last thing copied here.
A line with `tiles` holds the images of a message without words, side by side,
each cropped into its `columns` × `rows` box; `source` is null while one loads.
`imageViewer` (null when closed) is one preview fitted inside the terminal
with its aspect kept; the timeline stays mounted under it, so closing returns
to the same scroll position.

`mode` gains `userInput` (a question waits; "compose" resolves to it), `revert`,
`diff`, `imagePreview`, and `list` (the thread list has the keys: `sidebar.list.focus`, left
with Esc or `sidebar.list.blur`; no chord enters it yet). `diff.open {turnCount?, path?}` opens one turn (all changes
without one); the timeline's changed-file rows and the palette open it.

`terminal` is the selected thread's drawer, painted in the `layout.drawer`
slot: tabs, size and the active terminal's rows as styled text. The drawer's
open state and the height the user asked for feed the layout, which clamps the
rows; the emulator is sized from `layout.drawer.rows` and `layout.mainWidth`.
A terminal another client shares is as large as the smallest of them, and drawn
at that size.
The host runs one headless emulator per open tab (`terminalState.ts`), so
switching tabs never replays and only the shown tab tells the server its size.
Focusing it is `mode: "terminal"`, where Ctrl+C goes to the program. Actions:
`terminal.toggle/open/focus.toggle/new/next/previous/select {id}/close {id?}/clear/restart/copy`,
`terminal.input {data}`, `terminal.paste {text}`, `terminal.scroll {action}`,
`terminal.resize {height}` or `{delta}`. `host.settled()` resolves once
client calls and emulator writes have landed (tests wait on it). Copying goes
through `HostOptions.copyToClipboard` (OSC 52 in `src/index.ts`). In the
conversation, text the user drags over is copied when the button is let go, and
a click acts then too (`TimelineText.press` in `timelineRuns.ts`).

`files` is the workspace browser, the `rightPanel` kind `"files"`
(`FilesPanel.qml`, or `FileViewer.qml` while `viewer` is set): the visible
window of tree rows around the selection, and `viewer` for an opened file (a
slice of its lines from `top`). It opens focused (`mode: "files"`); another
panel kind or another thread closes it. Actions are `files.*`
(`filesState.ts`); stale listings and reads are dropped by generation.
A Markdown, CSV / TSV or HTML file opens rendered (`viewer.rendered`, laid out by
the timeline's Markdown renderer; `src/filePreview.ts`) and `s` switches to
its text. `e` edits a copy in `$EDITOR` (`features/editor.ts`); `i` opens the editor in the viewer (`mode: "fileEdit"`, a `TextArea` filled when
`viewer.editSeq` changes): the brick's timer asks for `files.editor.save` half a
second after the last key, Esc saves and leaves, and a refused write keeps the
editor open. `o` (or the palette, per editor) opens the file in an editor on
the environment (`shell.openInEditor`). `files.view {path, line, linked}` opens a
file from elsewhere; the `projectSearch` section (`projects.searchContents`)
uses it for its matches, and the timeline for a click on a file a message links
to (`linked`: when no file is at the path, the one it ends).

`agents` is the open thread's workers (`agentsPanel.ts`, rows from
`agentsState.ts`), the `rightPanel` kind `"agents"` (`AgentsPanel.qml`,
`^X a`, mode `"agents"` while focused). Workers come from the thread's
`subagents` (`presentTuiThread`); a worker is blocked when its own thread's
shell row has a pending approval or question, and blocked rows sort first.
Actions: `agents.next/previous`, `agents.select {index}`, `agents.open
{index?}` (opens the worker's thread), `agents.stop {index?}`, `agents.parent`
(back from a worker's thread), `agents.close`, and `agents.tick`, the panel's
once-a-second clock, which runs only while a worker is live. `agents.stop`
interrupts a run; it does not cancel the worker's task. It reads the run an
interrupt would stop (the worker thread's active run, or one whose background
work is still pending) and asks only when there is one. Confirming sends
`run.interrupt` with `stopDelegated` for that run, and only while it is still
the one to stop: a run that ended or was replaced while the question was open
gets a status instead.

`addProject` is the add-project flow (`addProjectState.ts`): source, then a
local folder or a repository and its clone destination, with the folders
under the typed path. `invite` is true while the environment has no
projects. Actions are `project.add` and `project.add.*` (`mode: "project"`).
An added project opens a new-thread draft for it (`thread.new {projectKey}`).

## Feature areas

Most of what the palette offers beyond the panes above lives in
`features/`: one file per area (keys, archive, conversation, editor, plans,
server, workspace, repository, appearance, context, reach), each a `Feature` with palette
commands and a `dispatch`. They own no brick. A feature talks to the user
through three things the host hands it (`features/kit.ts`):

- `menu`: a list in the picker (`Composer.pick`; `select`, kind `"choice"`), optionally with a
  search field (`select.query.set`). Choosing closes it, then runs the choice.
- `ask`: a one-line question in the prompt's place (`ask`, mode `"ask"`;
  `ask.submit {text}`, `ask.cancel`).
- `status`: the status line.

Their requests are in `src/featureClient.ts`, next to the client's core in
`connection.ts`. Actions a feature takes over from another controller
(`link.open`) reach it first: `features.dispatch` runs ahead of the thread view.

Keys they publish: `planStatus` (the agent's step list and the thread an
implemented plan went to), `extensionStatus` (what a Pi extension says of itself, as
rows above the prompt), `keybindings` (the live layers, which a rebind
rewrites), and groups appended to `settings` (`settingsGroups`: provider
instances, defaults, diagnostics; the host adds `Problems`).

The palette is the theme too: `theme.set {id}` and `icons.nerdFont.set {on}`
rewrite the one `THEME` object (and the icon registry) in place, and the host
repaints every key it styled. A brick must read colours from `Theme.colors`,
and host-styled text from the palette at build time, never from a captured
constant, or it will not follow.

A brick that handles the mouse needs a keyboard route as well: a chord, a
palette entry, or (for rows whose action the host chose) an entry in
`features/reach.ts`. The client runs with the mouse off (`HAL_C2_TUI_MOUSE=0`),
and `slice-mouse.steps.ts` fails on a mouse handler that has no route.

## Keys and actions

Chords live in one place: `KEYMAP_LAYERS` in `src/keymap.ts` maps each mode's
chords to host actions, and `ShellKeymap.qml` binds only the current mode's
layer (a new mode needs its own `Keymap` line there, or its layer never
binds). A new chord is a layer entry plus a reference entry in
`KEYBINDING_GROUPS` (`keymap.test.ts` fails when one is missing), not a
`Shortcut` in a brick. Keymap chords run before the focused field; an action
that does not apply right now (↑/↓ without two approvals or with text in the
prompt, ^A with nothing to approve, ^P with the terminal hidden) returns false
from `dispatch`, and the key reaches the field (the prompt's ↑/↓ then recall
earlier prompts through `composer.history.*`).

Some layer actions are aliases the host resolves (`handleAlias` in
`host.ts`): `thread.jump.N`, `timeline.pageUp/pageDown`, `terminal.focus`,
`terminal.grow/shrink`, `terminal.scroll.*`, `contextMenu.previous/next/run/close`,
`files.previous/next/scrollUp/scrollDown`, `rightPanel.previous/next/activate`,
`userInput.previous/next`, `checkpoint.revert.previous/next`,
`project.add.previous/next`, `settings.scrollUp/scrollDown` and
`diff.scrollUp/scrollDown`. A palette command is a host action too, so running
one is the same as pressing its chord.

The mode keymaps are unnamed, so a top-level entry in the user's
`keymap.json` reaches every mode (`{"ctrl+p": "palette.open"}`,
`{"ctrl+n": null}` unbinds). The thread list's keymap is named `list` (live
only in mode `list`, actions `next`/`previous`/`in`/`out`/`menu`/`leave`) and takes the file's
`"list"` section, so its single-letter keys never fire while something else
has the keys. The global layer names Ctrl+C `quit`, the action a keymap file
uses; the host runs it as `app.quit`. Plugins can ship their own `Keymap`s;
a higher `priority` wins a chord the shell binds.

The shortcuts the user saved on another client (the MC's keybinding rules) bind
here too. `src/savedKeys.ts` holds the order (keymap.json, then the saved rules,
then the built-in keys), the table of contract commands to host actions, and why
a rule is listed without being bound. They are the home MC's, whose cluster
shares them; `features/keys.ts` works every layer out anew on each change.

A key given in the client is written as `"rebound": {"<action>": "<chord>"}`,
applied to the default layers at start: a top-level `null` would take the old
chord from every mode that uses it. An action only the file binds has no layer,
so it stays a top-level entry. The engine cannot drop an override it was started
with, so `keybindings.retired` tells `ShellKeymap` which of those to let through.

## Plugins, problems and connection

- `plugins` lists what the QML engine registered (`items: [{ id, kind:
  "qml" | "script", file, order }]`), the plugins the user turned off
  (`disabled`) and the URL a downloaded one came from (`sources`, by id). The
  entry attaches the engine with `attachPlugins(enginePluginPort(engine))`;
  `pluginCatalog.ts` handles `plugins.refresh`, `plugin.remove { id }`,
  `plugin.load { file }`, `plugin.disable/enable { id }`, `plugin.install
  { url }` and `plugin.reload { file }` through that port. A disabled plugin's
  file stays where it is; `HostOptions.pluginStore` remembers it, and it is
  dropped again right after the engine starts, so a file that only fails once
  turned off is never a reason to lose it. A plugin is reloaded by reading its
  new version before the running one is unregistered: a version that does not
  parse leaves the old one running. Only dev mode (`HAL_C2_TUI_DEV=1`) watches
  plugin files.
- `pluginTabs` (`{tabs: [{key, title, environments, error}], selected}`) are
  the pages the MCs' plugins add, a tab each beside the threads
  (`pluginParts.ts`). The QML file is fetched with `plugins.file` and built by
  the shell's own engine through the port's `mount`, so only parts written
  with what opentui-qml has (QtQuick types) draw; one that needs Ljós or
  HalC2.Bricks fails to build and its tab shows why. A page is built the first
  time its tab is shown and only hidden after, so it keeps its state; while
  one is shown the key mode is `pluginPage` (Esc returns to the threads).
  Machines share a tab when they report the same version and served the same
  bytes, and a part's `plugin.call` and `plugin.watch` reach only the machines
  that serve it at that moment (#1803). A machine's reported revision only
  decides when its files are fetched, which is also done each time it sends its
  list, so files that changed under the same revision are noticed when it comes
  back. Parts are not sandboxed: their scripts run in the client's own process.
- Thread marks, the thread header and `sidebar.sections` come from the local
  machine's running plugins (`pluginParts.ts`: `listed`, `markOf`, `showThread`,
  and `pluginExtras` for what failed to build). Sidebar rows are text, so a
  kind's mark is its `label` in brackets; its `rowMark` QML file is not used.
  A thread a running plugin keeps out of the list stays hidden until the
  plugin's list is known. The parts are rebuilt on a new revision, other bytes
  or a new title of the open thread, and destroyed when the plugin stops.
- `problems` holds what the runtime reported through `onError`/`onWarning`
  (plugin load, setup and render failures, bad keymap entries, missing plugin
  directories), capped at 50. The runtime never throws for a plugin, so this is
  the only place a failure shows.
- `connection` is `{ state: "connecting" | "connected" | "reconnecting" }`, from
  the client's connection phase (`TuiClient.subscribeConnection`,
  `connectionPhases()` in `connection.ts`). A host serves one environment;
  switching disposes it and builds another on the same renderer (`index.ts`).

Slots the bricks expose: `statusbar` (StatusLine, `replace`, data
`{ status, title }`), `composer.actions` (ComposerFooter, around the model,
effort, mode and access controls, `append`) and `sidebar.footer` (Sidebar,
`replace`). A user `shell.qml` can change a mode:
`DefaultShell { statusLine.slotMode: "append" }`, `composer.actionsMode`,
`sidebar.footerMode`.

User config lives in the TUI config dir (`userConfig.ts`), read before the
terminal is taken over so a `keymap.json` that is not valid JSON stops the
launch with a readable error: `plugins/` is loaded as a plugin directory,
`HAL_C2_TUI_PLUGINS` adds files or directories (a path list), and `keymap.json`
