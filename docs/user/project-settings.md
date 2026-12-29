# Settings and project overrides

On desktop, the "Applying settings for …" sentence at the top of Settings pages picks
the project and environment a change applies to. Pages that only hold device preferences, such as
Appearance, don't show it. They start at **All projects** and **All environments**
and stay selected as you move between categories or search for a setting.

Preferences saved on this device, such as appearance, confirmations and browser profiles, always
show and ignore the selection. Everything else is stored on a server. Choose one environment to
edit its settings, or leave **All environments** to edit every connected environment at once.
Offline environments keep their current values; this is a bulk edit, not a synced global default.

Choose a project to override settings for it on the selected environments. A layers icon beside
each server row's title shows where the value comes from: the built-in default, the environment,
or a project override. Click it to see that chain on every selected environment. An override can
be reset to inherit again. Settings that cannot be overridden by a project are shown read-only
while a project is selected.

When the selected environments disagree, the control shows **Mixed** in place of a value and the
layers icon turns amber. Picking a value applies it to every selected environment.

Changing an environment value never touches a project's own override. When projects override the
setting you are editing, the layers icon counts them and the chain lists each one with its value:
click a project to jump to it, or **Reset all** to make those projects follow the environment
again.

Providers and diagnostics are per machine: they show one environment at a time, the primary
one until you pick another. Every other setting fans out to the selection.

On mobile, open **Settings** and use the filter in its header to choose connected environments
and a project. The filter stays available in server-setting pages. With **All projects** selected,
the **Server settings** categories and auto-settle controls in **Thread behavior** edit the
selected environments' defaults. Choosing a project edits its overrides on the selected
environments. Use **Use defaults** in a page to remove that page's project overrides.
Open **Settings › Projects & threads › Overview** to rename the project across its selected
connected checkouts and see where those checkouts live.
Settings that are environment-wide stay read-only while a project is selected. When selected
targets disagree, a control shows **Mixed** until you choose one value. Appearance, keyboard,
and other phone-only settings ignore the filter.

## Scheduled tasks on mobile

Open **Settings › Scheduled tasks** to create recurring tasks or manage existing
ones across your connected environments. Use the settings filter to narrow the
list by environment or project. Each task runs on the environment you choose,
using its project, model, and workspace settings. Fixed-time schedules use that
environment's time zone, which may differ from your phone's. An agent can also
schedule a task to run once at a date and time; it shows in the same list and
has no next run once it has run.

A task that runs on a webhook shows its URL in its editor, ready to copy. Set
where senders reach an environment's webhooks, such as a reverse proxy's
address, in **Settings › General › Webhook address** for that environment (in
the terminal, the **Webhook address** row of Scheduled Tasks). Its tasks then
show their full URL there on every machine. Without one, a task on another
machine shows and copies only the URL's path: send requests to that path at
that machine's address. The URL is the task's
credential: **Rotate URL** gives the task a new one, and the old one stops
working at once, so give every sender the new URL. If the URL changed since the
editor showed it, the rotation is refused and the editor shows the URL the task
has now.

A webhook task's prompt can fill in values from the request, such as
`{{body.text}}`. Each value reaches the agent marked as request data, and
skills, files and commands mentioned in it do nothing: write the ones the task
should use in the prompt itself. The marking does not stop the agent from
following what the request says, so give a task that anyone can call only the
access it needs.

In the terminal, a webhook task's editor also takes filters, such as
`body.action equals opened`: the task runs only for requests that match all of
them. Put a value in quotes when spaces around it count, as in
`body.text startsWith "deploy "`. Its **Duplicate request key**, such as `{{headers.x-github-delivery}}`,
drops a request a sender repeats within seven days.

To run once for a burst of requests about the same item, such as several edits to one pull
request, set **Group requests by** to what names the item, such as `{{body.pull_request.number}}`,
and **Wait (seconds)** to 10 to 3600. The first request starts the wait; when it is over, one run
starts with the newest request. The task's recent runs show which requests are waiting and which
were grouped.

You can edit, pause, resume, run immediately, or delete a task from the list.
Leaving an edited form asks before discarding unsaved changes. Each task is
stored once on its environment, so every surface that shows it edits the
same task.

Deleting a thread also deletes the tasks that run in it, along with their
webhook URLs. Archiving the thread keeps them.

Editing a saved task lists its recent runs, newest first, and the runs it
skipped. A task bound to a thread skips a run while its last prompt is still
waiting in that thread's queue, so a busy thread never piles up prompts.

## Defaults and inheritance

General contains the model and workspace for new threads. Integrations controls agent browser
access. Source Control contains automatic pull, the default pull request merge method and text
generation. The same rows edit environment defaults or project overrides depending on the
project crumb.

If you hide the model a project starts new threads on, the project uses the environment's default
model until you show it again.

The Project category, shown while a project is selected, holds the project's name, icon, workspace
trust, actions, checkouts and removal. Actions belong to a project: editing them creates the
project's own list
on each selected environment, and reset returns to the environment's shared list. A project's
`hal-c2.json` actions can be imported there.

In a trusted project, a new worktree runs the saved action marked to run on worktree creation. If only the checkout's
`hal-c2.json` marks a setup action, HAL-C2 still creates the worktree and starts the agent, but
skips the script and explains why in the setup details. Import or save the setup action under
**Settings › Project › Actions** to run it in later worktrees.

An action marked `"runOnSettle": true` in `hal-c2.json` runs in a thread's worktree each time the
thread settles, for a teardown such as `docker compose down`. One action of a project can have the
mark, and it needs the same trust and import as a setup action. It runs only in a worktree no other
open thread uses, never in the main checkout, and is stopped after 30 minutes. In the terminal
app you can also set it on the action's own page; the action that had the mark gives it up.

An action marked `"stopOnSettle": true`, such as a dev server, is stopped when its thread settles.
Its output is kept, and terminals you opened yourself keep running. In the terminal app this too is
set on the action's page, and it counts from the action's next run.

### Workspace trust

Projects added from a folder or cloned from a repository start **untrusted**. Projects that were
already registered before workspace trust was introduced stay trusted, as do projects imported
from an older installation, so their existing setup keeps working.

While a project is untrusted, HAL-C2 defers its setup script and does not run `mise` or `direnv`
configuration for agent sessions. Running a project action first asks you to trust the project;
the command does not run before that confirmation. The worktree setup details and the thread's
project actions also offer **Trust project**. From project settings, the choice applies to every
selected checkout of the project.

To decide, inspect the checkout and the commands in **Settings › Project › Actions**. Choose
**Trust project** under **Settings › Project › Workspace trust** only if you are comfortable with
the repository supplying commands that run with your account's permissions. Choose **Mark
untrusted** there to reverse it. In the terminal client, use **Settings › Projects › Workspace
trust**, or the command palette's trust command.

Trust does not bypass an agent's normal tool permissions or mise's and direnv's own trust checks.
Providers with per-session workspace controls also receive HAL-C2's trust choice: Claude, Codex,
OpenCode, Cursor, Pi, and Muse Code defer supported repository-local settings, hooks, extensions,
skills, or MCP configuration while untrusted. Grok, Antigravity, and agents from the ACP registry
have no such switch, so a turn in an untrusted project notes that they may still load the
repository's own configuration. Grok applies its own folder trust, so a folder you trusted in Grok
stays trusted there.

Settings a repository can also declare in `hal-c2.json`, such as the workspace for new threads,
resolve in one order: a project override, then the environment setting, then `hal-c2.json`, then the
built-in default. Leave a setting on **Inherit** to let the next tier decide.
Browser access changes apply when an agent session next starts.

New worktrees initialize git submodules recursively. If that step is slow because the repository
declares many nested submodules, set **Submodules** in **Settings › General** (with the project
selected to override it there) to **Top level only** to stop at the ones the repository declares
itself, or **Skip** to leave them for a setup script. It resolves in the same order as the
workspace default: a `"worktreeSubmodules"` value in the `hal-c2.json` of the branch being checked out
applies when the project and environment are both on **Inherit**.

## Pin and archive projects

Pin the projects you use most to list them first wherever you choose a project. Archive one you
are done with to take it out of those lists. Its threads, settings, files and scheduled tasks
stay as they are.

In the terminal, open the project in **Settings › Projects**, or run **Pin project** or
**Archive project** from the command palette. `Ctrl+Shift+P` pins or unpins the highlighted project
wherever the terminal lists them, if your terminal reports that key. An archived project stays
listed in **Settings › Projects**, where you can unarchive it. Adding its folder again also brings
it back. You can ask an agent to pin or archive a project too.

A project on several machines counts as pinned when any of them has it pinned, and as archived
only when all of them do. A machine on an older HAL-C2 cannot keep either: update it first if
the choice is missing.

## Storage cleanup

Open **Settings › Storage** to enable automatic cleanup on one machine or all connected
environments. Policies are off by default and run on the server at startup, when changed, and
hourly. Offline machines keep their existing policies.

Select a project to set **Automatic worktree cleanup** to **Inherit**, **Off**, or **Custom**.
Inherit follows each machine's rules; Off keeps that project's worktrees until you remove them
manually. Custom applies separate worktree rules to the selected project or checkout. Browser
captures and log retention remain machine-wide.

**Worktree location**, at the top of the worktrees section, sets where each machine creates new
worktrees, such as a folder on another drive. It takes an absolute path or `~/…`; leave it empty for
the default under the HAL-C2 home. Existing worktrees stay where they are, and cleanup still finds
them.

Worktrees can be removed after a chosen number of inactive days, after merging, or when they
have no commits beyond the default branch. Only HAL-C2-managed worktrees are eligible. Active
sessions, shared worktrees, uncommitted changes, repositories cloned inside the worktree,
folders that cannot be read, and ignored files other than `node_modules` prevent removal. Branches and thread history stay; starting another turn recreates the checkout.
Merge cleanup requires the commits to be included in the remote default branch, or a squash-merged
pull request whose last commit is the worktree's current one.

You can ask an agent in a full-access thread what cleanup would remove from its project and why the
rest stays, or to run it. It follows the rules you chose and cannot turn one on.

Enable **Delete worktrees with deleted threads** to remove safe worktrees after their last
thread is deleted, including archived threads and worktrees left by earlier deletions. The
server waits for sessions and terminals to stop and retries skipped worktrees after restart.
Existing prompts for deleting a worktree manually remain available when this policy is off.

An agent can register a directory outside its worktree, such as a build folder, to its thread. In the
terminal client, **Delete registered directories of merged threads** deletes such a directory with
everything in it once every pull request linked to the thread is merged or closed and the thread has
no work left. Turning it on also removes those of threads already done. It takes no account of other
threads or programs using the same directory. **Registered directories** on the same page says which
will go and why the others stay. To see what one thread takes on disk in the terminal client, open
the thread's menu and choose **Thread details…**.

Browser captures and rotated logs have separate retention periods. Expired capture links stop
working. Current logs, message attachments, and browser profiles are kept.

## Project icons

Select the project and open Project to choose an icon, emoji, monogram, or image. The choice applies to
every checkout in the project group and appears on connected clients. Choose **Automatic** to let
HAL-C2 detect an icon again.

Choose **Monogram** in the icon picker to set one or two letters or numbers and a color.

When no image is found, desktop shows a two-character monogram with a color
from the icon palette, derived from the saved project name. For example, `Nebula` becomes `NA`,
`Silver Orchard` becomes `SO`, and `M7 Forge` becomes `M7`.

## Keep the default branch current

In Source Control, enable **Automatically pull** to keep the default-branch checkout up to date
with its configured upstream. Choose an environment to set the default or a project to override it.
On mobile, use **Settings › Source control** to change selected environment defaults or project overrides.

HAL-C2 only pulls when it can fast-forward and the checkout has no changed files, untracked files,
or local commits. It skips checkouts on another branch or without an upstream. If a checkout has
local work, resolve it yourself before automatic pulls can resume.

## Project environment

An agent started from HAL-C2 gets the environment of the HAL-C2 server, not of a terminal opened in
the project. If the project's tools or its `.mcp.json` rely on variables that mise, direnv or a
`.env` file set, select the project, open Project and choose a **Project environment**:

- **mise and direnv** loads what `mise env` and an allowed `.envrc` set in the thread's checkout
  (its worktree, for a worktree thread).
- **A dotenv file** loads one file from the checkout, `.env` unless you name another.

In the terminal client, open **Settings › Projects**, pick the project and change **Project
environment** there.

Loading runs the checkout's own configuration whenever an agent session starts, with your
account's permissions unless the project's agent is sandboxed, so only turn it on for checkouts you
trust. mise's `mise trust` and direnv's `direnv allow` still apply: HAL-C2 tells you to run them
instead of loading a configuration they have not approved.

In a project whose agent runs in the [agent sandbox](#agent-sandbox), the configuration runs in the
OS sandbox too, in either tier: it cannot read your home folder, and reaches only the project's
allowed hosts. The variables reach the agent and nothing HAL-C2 starts around it. One that points a
sign-in at a folder outside the checkout, such as `CLAUDE_CONFIG_DIR`, is left out and the thread
says so; set it for the provider under **Settings › Providers** instead. A `CODEX_HOME` inside the
checkout reaches Codex, but a `--profile` in the provider's launch arguments is still read from your
own Codex home.

The setting belongs to the machine the project lives on. A thread moved to another machine loads
that machine's project environment, if it has one. The values are never shown to clients. Variables
HAL-C2 or the provider set for a session, such as a provider's home directory, are kept. If loading
fails, the session starts without the project's variables and the thread shows why. Choose **Off**
to stop loading the environment for new sessions.

## Agent sandbox

Choose a containment tier under **Agent sandbox** in a project's Project settings (in the terminal
client, **Settings › Projects**). **Off** runs agents normally, **OS sandbox** uses the host's
sandbox, and **MicroVM** runs each provider process in a Linux guest. The tier applies from the next
session a thread starts: an idle session restarts before its next turn. The composer names the active
tier beside the prompt.

A contained agent:

- writes only to the thread's checkout (its worktree, for a worktree thread, and the repository's
  git folder), its provider's own folders and a temporary folder. Your home folder is hidden apart
  from the tools on your `PATH`, your git settings and mise's settings in `~/.config/mise`. The agent
  can read a token written under `[env]` there, so keep tokens somewhere else. A
  [code review's sandbox](code-review.md#reviews-in-a-sandbox) shows neither of those settings.
- reaches only its provider's own hosts, GitHub, GitLab, Bitbucket and Codeberg over HTTPS and SSH,
  and the hosts you add under **Allowed hosts**. Name a host as `example.com`, its subdomains as
  `*.example.com` (which does not include `example.com` itself), or a port other than HTTPS as
  `host:8443`. Package registries and any other host stay blocked until you list them. When the
  sandbox turns an agent away from a host, the turn says so; **Allow** on that notice adds the host
  to the project's allowed hosts, and the thread's next turn can reach it.

Git over SSH works in the OS sandbox, through the same allowed hosts: SSH uses port 22, so list your
own forge as `git.example.com:22`. The agent signs with your running SSH agent (`SSH_AUTH_SOCK`),
which is the only part of your SSH setup it can use: your private keys and SSH config stay hidden,
and your `known_hosts` is read but never changed. A forge whose key differs from your `known_hosts`
is refused, and one you have not connected to before is accepted for that session. Without an SSH
agent, or in the microVM tier, use HTTPS remotes. A provider's own sandbox still runs inside this
one.

A contained agent can write the repository's git settings and hooks, so the git HAL-C2 itself runs in
the project, for commits, checkouts, diffs and worktrees, is contained too, in either tier. That
needs the OS sandbox on the machine. In such a project:

- Commits, checkouts and merges run the repository's hooks in the sandbox, with the project's allowed
  hosts.
- Fetches, pulls and pushes use your own sign-ins, but leave out what the repository's settings say
  about them, such as `core.sshCommand` or `credential.helper`, and do not run its `pre-push` hook.
  Put what you need in your own git config instead. HAL-C2 does not push to a folder on the same
  machine.
- Commits are signed with SSH keys only. GPG's agent is out of reach, so a commit that must be signed
  with GPG fails.
- Files in Git LFS that need a sign-in stay pointers after a checkout. Run `git lfs pull` in a
  terminal to get them.

This covers what HAL-C2 runs. Git you run yourself in that checkout, or HAL-C2 runs after you turn the
sandbox off, trusts what the agent left there.

The OS sandbox needs Linux with `bubblewrap` and `socat` installed and unprivileged user namespaces
allowed. macOS has a sandbox profile that has not been tested yet, so
[code reviews](code-review.md#reviews-in-a-sandbox) do not use it. Windows has no OS sandbox.

The microVM tier currently needs x86_64 Linux, `/dev/kvm`, and HAL-C2's pinned VMM and guest image in
the MC's cache. The image builder is in the MC's `priv/agent-microvm` directory; a maintainer must
build it before this tier is available, and again after each update of HAL-C2, which may change what
the guest needs. The guest has no network device. Its control channel, stdio,
and allowlisted egress cross vsock, and its workspace and provider files use host-checked virtio-fs
mounts. Mount paths are checked after resolving symlinks; a workspace path that resolves outside the
workspace is refused.

A machine that cannot make the selected tier never runs the agent uncontained: the turn fails and
the thread says what is missing. Before you send, the prompt shows **Can't sandbox**, and the
project's settings give the reason. A project on another machine of the cluster shows that machine's
containment. Choose **Off** to run the project's agents without containment again.

The sandbox also holds when HAL-C2 starts an agent in the project without a turn: to list or delete
its sessions, read its skills, write a commit message, or move an OpenCode session to another
machine. If either machine cannot make the sandbox, the moved thread continues from a summary instead
of the agent's own session, and the move tells you why. An agent from the ACP Registry that keeps its
sessions in your home folder lists none while the sandbox is on, because that folder is hidden from
it.
