# Keybindings

Customize shortcuts in **Settings › Keybindings** on desktop. That page
also lists the command IDs and defaults available in your version.

With the keyboard, Tab reaches the list once: Up and Down move between bindings,
Return goes into one to change it, and Escape comes back out.

## Composer controls

In **Settings › General › Send shortcut**, choose whether Enter sends, requires
`mod+Enter` for multiline prompts, or always requires `mod+Enter`. `Shift+Enter`
inserts a new line. This applies to the desktop composer at desktop widths.

**Follow-up behavior** chooses Queue or Steer while the agent runs. Use
`mod+Enter` to do the opposite for one message, even when the send shortcut
requires a modifier. In a new thread, `mod+Alt+Enter` starts the thread in the
background and opens a fresh composer. Change either shortcut in
**Settings › Keybindings** under **Composer: Opposite Queue or Steer Action** or
**Composer: Start in Background**. These bindings take priority over the send
shortcut. Click the send button to use the configured follow-up behavior.

In the terminal client, `Ctrl+X` and then `u` sends what you wrote, in an existing thread too,
and opens a fresh new thread in the same project. A shortcut saved for **Composer: Start in
Background** does the same there.

When an active turn has queued messages, `mod+Shift+Enter` sends the first as a
steer. Change it under **Queue: Send First Queued Message as Steer** in Keybindings.

Use `mod+shift+m` to choose a model and `mod+shift+h` to choose a host.
Use `mod+shift+e` for effort, `mod+shift+a` for access mode, `mod+shift+x` for the
workspace, and `mod+shift+g` for the Git branch. The workspace menu includes the
current checkout, a new worktree, and the previous worktree when available.
Use `mod+shift+l` to reuse the previous worktree directly.

In the model picker, press Left in an empty search field or Shift+Tab to reach
the provider list. Use Up/Down to move and Enter to choose. Right returns to
model search. `mod+shift+up` and `mod+shift+down` switch providers directly and clear the
search. These provider shortcuts can also be changed in Settings.

These shortcuts run inside the focused desktop client. `mod` uses Command
on macOS and Ctrl on Windows and Linux, including GNOME, KDE Plasma, Niri, and
Hyprland. If a custom desktop shortcut takes the same keys, choose another binding
in Settings.

## Copy pull request references

With a PR open in the right panel or on the Pull Requests page, use `mod+shift+c`
to copy its URL and `mod+shift+k` to copy its number with a `#` prefix.
Both shortcuts can be changed in Settings. Search for “Copy Link or Thread ID”
or “Copy Number”. They copy the selected PR and leave terminal input alone.

## iPad

With a hardware keyboard, use `Cmd+1` through `Cmd+9` to open the first nine
displayed threads. The shortcuts follow the current list filters and order.
`Cmd+K` opens the command palette to search commands, projects, and threads.
Use the arrow keys and Return to choose a result, or `Cmd+1` through `Cmd+9` to
choose directly. Escape or `Cmd+K` closes the palette. Start a search with `>`
to show only actions.

In the composer, Return sends and `Shift+Return` inserts a new line. `Cmd+Return`
also sends. To make Return insert a new line instead, change the Return key
behavior in Settings › Keyboard.

## Edit the configuration file

Keybindings live on the environment's machine, in `keybindings.json` in HAL-C2's
[config directory](./install.md#where-hal-c2-keeps-its-files), `~/.config/hal-c2/keybindings.json`
by default. You can edit this file directly.
It is a JSON array of rules:

```json
[
  { "key": "mod+g", "command": "terminal.toggle" },
  { "key": "mod+shift+g", "command": "terminal.new", "when": "terminalFocus" }
]
```

The file holds only your own rules. It does not exist until you change a shortcut in
Settings or create it yourself, and the defaults stay out of it. When an update brings a
default that overlaps one of your shortcuts, [rule order](#precedence) decides which runs.
Changes you save to the file apply within a few seconds, without a restart.
A change made in Settings writes only the rule it is about; the rest of the file stays as
you wrote it.
Invalid rules are ignored and stay in the file. If the file cannot be parsed, HAL-C2 uses
defaults and leaves the file alone: changes made in Settings are refused until you
fix or remove it.

## Rule shape

Each rule requires a `key` shortcut and a `command` ID. An optional `when`
expression restricts when it runs.

Project scripts use `script.{id}.run`, such as `script.test.run`.

## Key syntax

Join modifiers and a key with `+`, such as `mod+shift+d` or `ctrl+l`.
`mod` means Command on macOS and Control elsewhere. Other modifiers are
`cmd` / `meta`, `ctrl` / `control`, `alt` / `option`, and `shift`.

## When conditions

Available context keys are `terminalFocus`, `terminalOpen`, `previewFocus`,
`previewOpen`, `modelPickerOpen`, `composerFocus`, `composerDraft`,
`turnRunning`, `editableFocus`, `filesFocus`, and `isDesktop`.
`editableFocus` is true while a text field, the composer, or another editor has
the keyboard. `filesFocus` is true while the diff or the files beside a thread have it.
`isDesktop` is true in the desktop app. Unknown keys evaluate to `false`.

`mod+1` through `mod+9` jump to the first nine threads, and to models while the
model picker is open.

Combine keys with `!` for not, `&&` for and, `||` for or, and parentheses:

```json
{ "key": "mod+j", "command": "terminal.toggle", "when": "terminalOpen && !terminalFocus" }
```

## Precedence

The last rule whose key and condition both match wins, even if it belongs to a
different command. Put a more specific rule after a general one when they share
a shortcut.

## In the terminal client

The terminal client has its own default keys, and also uses the shortcuts you save
here, with `mod` as Ctrl. Its `keymap.json`, which **Rebind a key…** in its command
palette writes, goes before them. Its **Settings** page lists your saved
shortcuts and says why one does not work there.

## Commands with special behavior

`thread.stop` interrupts the running turn in the focused thread. It has no default
shortcut; assign one in **Settings › Keybindings**.

`thread.forceStop` kills the focused thread's agent and its processes once the
agent has not answered a Stop, as the thread's **Force stop** does. Until then it
does nothing. It has no default shortcut on the desktop; the terminal client's is
`^X x`.

`thread.undo` (`mod+z` by default) reverses the actions shown in the notice at the
bottom of the sidebar, such as unpin, settle, snooze, or archive. Consecutive
actions of the same kind undo together. The notice remains available for five
seconds after the latest action. The default shortcut skips text fields and
terminals so native undo keeps working there.

`navigation.back` (`mod+[` by default) and `navigation.forward` (`mod+]`) move
through the pages you have visited, like a browser's back and forward buttons.

`chat.new` may ask you to choose a project when there is more than one.
`chat.newLocal` skips that chooser. Both use your
[new-thread defaults](./thread-sidebar.md#start-a-thread).

## Reserved shortcuts

In the desktop app, `mod+w` closes the focused terminal or the active right-panel
tab. When nothing remains to close, it closes the window. To keep `mod+w` for
the window, rebind `rightPanel.close` and `terminal.close` to an available
shortcut such as `alt+w`.

Many defaults include `!terminalFocus` so they do not intercept terminal input.
Keep that condition when remapping them if you want the same behavior.

## Desktop quit shortcut

Use `Cmd+Q` on macOS or `Ctrl+Q` on Windows and Linux. In the default **Hold** mode,
hold for 1.2 seconds or press twice within 500 milliseconds. Holding requires
keyboard repeat; if repeat is disabled, use two presses or the application menu.

Change **Settings › General › Confirmations › Quit shortcut** to **Direct** for a
single press or **Double press** for two presses only. Choosing **Quit** from the
application menu always quits immediately.
