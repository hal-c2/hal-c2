# Welcome wizard

HAL-C2 shows a setup flow when you open a new installation. Existing workspaces
skip this flow.

## Connect your computers

Select one or more computers to set up. If you opened HAL-C2 from the desktop app, that
computer is already connected and selected. It is identified by its name, which
may differ from the device running the app.

You can add more computers before continuing:

- **Add a computer** connects directly to an MC on your network or tailnet.
  Run `pair --tailscale` on that computer (`./hal-c2-mc-<version>-<platform> pair --tailscale`
  with the [installed MC file](./install.md#command-line), `mix hal_c2.pair --tailscale` from a
  checkout) and paste the pairing link.
  For a LAN address, start the MC with `HAL_C2_MC_HOST=<address>` and run
  `pair http://<address>:<port>` the same way.

Saved computers and computers in your cluster are selected by default. Uncheck any you do not want to set up; this does not disconnect them.
Continue when your selected computers are connected: the wizard names the ones it is
waiting for, and you can uncheck them to go on without them. Setup checks
agents across the selected computers, then offers project import grouped by computer.

If HAL-C2 cannot confirm the workspace during startup, the setup flow shows
**Still connecting** instead of opening the app. Select **Reload** to try again.

If HAL-C2 cannot read your saved settings, it shows **Could not read settings**.
Select **Retry** after storage becomes available. Setup does not replace
unreadable settings with defaults.

## Check your agents

HAL-C2 checks each selected computer for Claude Code and Codex. If an agent is
not installed or signed in, select its action to open a terminal with the
correct command ready to run. Install uses the vendor's own installer, which
keeps **Update now** working in Settings. Other providers can be enabled in
Settings.

The setup terminal uses the home directory and environment configured for the
selected provider instance. Sensitive values remain redacted in Settings and
terminal metadata while the terminal process can use them.

## Import your projects

HAL-C2 finds directories that Claude Code or Codex has used, and Pi's once Pi is
enabled. Git repositories are listed first, newest activity on top. When the
remote is on GitHub, the group shows the repository as `owner/name`. Clones with
the same remote share one group. Directories that are not git repositories sit
under "Other folders".

The default selection includes git repositories active within the last 30 days
with at least three conversations. Use the checkboxes, or "Select all" and
"Select none", to change the selection. Linked git worktrees, Codex scratch
directories under `Documents/Codex`, and anything under `Downloads` are not
offered.

A large or malformed history can reach the scan limit. HAL-C2 keeps the
projects it found and warns when projects or conversations may be missing.

Imported projects include Codex, Claude and Pi conversations active within the
last 30 days. You can continue those conversations in HAL-C2.

Conversation import is best effort. HAL-C2 keeps the first user prompt and the
newest remaining visible user and assistant messages, with 200 messages total.
A longer conversation starts with a notice of how many older messages were left
out. Of a Pi conversation with branches, HAL-C2 imports the branch you were last on.
It omits tool activity and attachments. For Codex, it omits generated setup
context only when a canonical user event and a valid shared turn ID identify the
same user turn. Ambiguous legacy or response-only context stays in the imported
conversation so HAL-C2 does not remove user text. It reads one conversation at
a time and skips files larger than 4 GiB. It ignores malformed records and skips
unreadable or unparseable conversations.

Each import attempt reads up to 100 conversation files per project. Run import
again to continue a large batch.
Completed conversations are not imported again. You can continue without the
remaining history.

## Make it yours

On desktop, the last step chooses light or dark, a theme and a layout. Each choice shows at once,
and **Start using HAL-C2** keeps them. Continue without choosing anything to start with the defaults.

All of it stays in **Settings › Appearance**. The [Theme editor](theme-editor.md) makes themes of
your own, and a shell file of your own can replace the [layout](appearance.md#layout) entirely.

You can continue without configuring agents or importing projects, or return to an earlier step
using the setup progress bar. Navigation pauses while an import is running.

The terminal client shows a single Welcome page instead of these steps. It lists the agents on
the machine, each with the one thing it needs next, and signing in or installing runs in a
terminal below the page. **Start** needs one agent that is ready; **Start without an agent**, or
Escape, goes on without. Recent projects are imported when you start, unless you clear the checkbox.
Started with a pairing link, the terminal client goes to that computer instead. To see the page again, run
"Welcome page" from the command palette, or open **Settings › Updates › About**.

To import later in the terminal client, run "Import agent sessions" from the command palette, or
open Settings and press `i`. With several connected machines, the Machine row
picks which one to import from. You can leave the page while an import runs.
