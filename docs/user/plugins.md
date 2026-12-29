# Plugins

A plugin adds something small of your own to the desktop app: a clock in the
status bar, a quota meter under the thread list, a button beside the composer.
Each plugin is one QML file.

## Add a plugin

Open **Settings › Plugins**. Put a plugin file in the folder named at the top
of that page, or paste the address of one into **Load from URL**. HAL-C2 asks
before it downloads anything: a plugin from a URL is not signed, and a plugin
can do whatever the app can.

A plugin shows up as soon as its file is in the folder. Saving the file again
replaces the plugin while the app runs. If the new version has a mistake, the
version that was already running stays and the page says what went wrong.

## Turn a plugin off or remove it

**Disable** keeps the file and hides what the plugin added; **Enable** brings
it back. A disabled plugin stays disabled when you restart. The trash button
deletes the file.

## Write a plugin

A plugin names the places it adds to:

| Place              | Where it shows                                 |
| ------------------ | ---------------------------------------------- |
| `sidebar.footer`   | Under the thread list                          |
| `composer.actions` | With the composer's own actions                |
| `statusbar`        | Along the bottom of the window                 |
| `window.overlays`  | Over the whole window (desktop and phone apps) |

```qml
import OpenTUI

Plugin {
    pluginId: "clock"

    property string now: new Date().toLocaleTimeString()

    Timer {
        interval: 1000
        running: true
        repeat: true
        onTriggered: now = new Date().toLocaleTimeString()
    }

    Contribution {
        slot: "statusbar"
        Text { text: now }
    }
}
```

The same file works in the terminal client. Keep to `Text`, `Row`, `Column`,
`Rectangle` and `Timer` if you want it on both. A plugin that names a place the
app does not have is listed as loaded and shows nothing.

### Show times the way the user reads them

In the desktop app, `Format` from `HalC2.Bricks` writes times as the rest of the
app does: in the user's **Time format** (**Settings › General**: System
default, 12-hour or 24-hour) and locale. Each function takes a `Date`, an ISO
8601 string or milliseconds since the epoch, and returns `""` for a missing or
invalid time.

| Function              | Gives                                   |
| --------------------- | --------------------------------------- |
| `Format.time(at)`     | `18:05`, `6:05 PM`                      |
| `Format.date(at)`     | `9/20`, or `9/20/2025` in another year  |
| `Format.dateTime(at)` | `9/20 18:05`                            |
| `Format.relative(at)` | `just now`, `5m ago`, `in 2h`, `3d ago` |

```qml
import HalC2.Bricks

Text { text: Format.dateTime(order.placedAt) }
```

A text bound to one of them changes as soon as the user picks another time
format, and one bound to `Format.relative` moves on once a minute.

## Plugins that run on your MC

Some plugins do work on a machine rather than in one app, such as
[agent code review](code-review.md), the [planner](planner.md), the
[issue tracker](issue-tracker.md), [maintenance](maintenance.md), the
[office](office.md), [memory](memory.md), [observability](observability.md),
[CLIProxyAPI](#cliproxyapi), [browser import](browser-import.md),
[dictation](dictation.md), [web push](web-push.md), which carries the MC's
alerts to your phones, [SnapShots](snapshot.md) (the bundled Snap Shot
plugin), [GitHub](github.md) and [Forgejo](forgejo.md) hosting, the
[theme editor](theme-editor.md), [devices](devices.md), the simulators and
emulators beside a thread, [Ljós Studio](ljos-studio.md), and the providers [Grok](grok.md),
[Cursor](cursor.md), [Antigravity](antigravity.md), [Pi](pi.md), [Muse Code](muse.md), [OpenCode](opencode.md) and the [ACP Registry](acp-registry.md), each the provider itself as a plugin. They are
folders with a `plugin.json`, and each MC runs its own: put the folder in
`plugins` under the MC's data directory
(`~/.local/share/hal-c2/elixir/plugins/` on Linux). **Settings › Plugins** lists
them under the machine that has them, with what they do, who made them and
screenshots. A folder you put there later shows up after **Look for plugins**
beside the machine's name, or the MC's next in-place update.

Some of these plugins ship with HAL-C2 itself. Their entry says **Bundled
with HAL-C2**: they come with every MC, you can turn them on or off, and
there is nothing to remove. A folder in the MC's `plugins` with the same name takes
the bundled one's place only if the `version` in its `plugin.json` is newer than the
bundled one's; the entry then says so, and removing the folder brings the bundled
one back. An older or equal folder is not used, and the bundled entry says why. A bundled plugin that took over
something HAL-C2 itself used to do keeps working as it did: if you used the
old thing, its plugin is on after the update with your settings moved into
it, and only something new it asks for waits for you.

A plugin you add yourself is off until you turn it on; it cannot turn itself
on. (A bundled plugin that replaces something that was on by default is on
until you turn it off, unless you had turned that thing off: then the plugin
stays off after the update. A folder that takes a bundled plugin's place
keeps that plugin's default; a new name of your own still starts off.)
Turning it on shows what it asks to
do, such as commenting on pull requests or starting threads, and why. It runs
only if you accept, and an update that asks for more waits until you accept
again. Plugins that run code on the MC say so: they can do anything the MC can.
What a plugin asks for limits what it may do on the MC, not in the app: its
pages and other parts run in the app with the app's access, like any UI plugin,
so install only plugins you trust.

Turning a plugin on or off, **Look for plugins** and **Check that it compiles**
need a device that may manage access, as an administrator's may. Settings and
actions that change what a plugin runs or what it lets reach this machine, such as
CLIProxyAPI's proxy, its accounts and keys, or Code Review's repositories, agent,
access and trusted logins, need a device that may use terminals, as an ordinary
pairing may. A device paired without that is told why its change was refused.

A plugin whose flow nodes run in a sandbox needs Linux with bubblewrap and
prlimit, and a machine that lets bubblewrap create user namespaces. Where it
cannot, its entry says **Its nodes cannot run** and why. Ubuntu 24.04 and later
refuse them through AppArmor: give `bwrap` an AppArmor profile that allows
`userns`, or set the sysctl `kernel.apparmor_restrict_unprivileged_userns=0`,
then open the plugin list: the plugin tries its sandbox again, at most once a
minute, and its nodes run once it starts.

To see whether a plugin's code compiles without turning it on, use **Check that
it compiles** on its entry; the entry then says where the code fails, until the
plugin changes or you turn it on. The check grants nothing and leaves nothing
running, but compiling still runs some of the plugin's code, so check only
plugins you would consider running.

What a running plugin adds reaches every app connected to that machine:

- **Pages** are tabs next to **Threads** at the top of the window. Switch with a
  click, the command palette or **Ctrl+Alt+]** and **Ctrl+Alt+[** (**⌘⌥]** and
  **⌘⌥[** on macOS; **Ctrl+PageDown** and **Ctrl+PageUp** in the terminal client, where
  **Esc** also goes back to the threads). A plugin on several machines has one
  tab when they run the same version with the same page. Otherwise each different
  page has its own tab, named with its machines. On a phone the tabs sit above
  every screen but Settings; swipe them sideways when they do not fit, and
  **Back** from a page returns to the threads.
  The terminal client draws a page written with plain QtQuick types; a
  page that needs the desktop's own components says so in its tab.
- **Threads it starts** carry its mark in the thread list and its header above
  the conversation (the terminal client shows the mark as the kind's label in brackets). A plugin can keep its threads out of the list and show them
  on its page instead. They stay on their machine while the plugin runs there.
  Turn the plugin off and they are ordinary threads again, free to move, unless
  the plugin keeps its threads on their machine for good, as Code Review does.
  The threads it starts from then on cannot be moved or exported, even once the
  plugin is off or removed. The ones it started before stay too, but only while
  the plugin is installed.
- **Provider instances** appear in **Settings › Providers** when it asks to
  **add provider instances of its own and keep them set up**, to route agents
  through a proxy it runs, say. Rename, switch off or delete them like your own; it
  reaches only the ones it added, never yours, whatever they are called. Turn the
  plugin off or remove it and they leave, your changes to them too; turn it on and
  it adds them afresh.
- **Settings** open from the plugin's entry in **Settings › Plugins**. What the
  plugin refuses stays unsaved, with its reason. A plugin that failed can be
  restarted there.

### Plugins that watch your agents

Some plugins help agents work: they cut wasted tokens, catch an agent going in
circles, or keep notes across turns. What they ask for when you turn them on
says how far they reach:

- **See what agents do** lets a plugin follow every thread on the machine: the
  tools agents call, what those return, and the tokens each turn uses. It can
  also read the turns a thread ran before.
- **Add context and turn tools off** lets it put a note ahead of the first
  message of a new conversation and turn some of the agent's tools off. It is
  asked once as the conversation starts, and the conversation keeps that answer
  to its end. Claude turns off tools by name and Codex by capability; other
  agents get the note alone.
- **Send messages to agents** lets it steer a turn while that turn works, as if
  you had typed into the composer.
- **Show notices** lets it put a notice in a thread. A notice can offer
  **Stop**, which stops the turn it is about while that turn works.
- **Use your text model** lets it ask the **Text generation model** (**Settings
  › General**) to write for it, on your account with that provider.

TokenEconomizer is one of these. Its loop guard redirects an agent that keeps
repeating the same failing edit and check, and offers you a stop if it still
does not recover. Its tool pruning counts the tools a project's conversations
had loaded and never used, and once they have gone unused through 10 turns over
at least 2 conversations (or 5 conversations, however short), leaves them out
of the next conversation: Claude's tools by name, Codex's capability packages,
and nothing on agents whose tools cannot be turned off. Work-surface tools and
any tool an agent has ever used are never proposed. By default it applies by
itself once the project has been quiet an hour; set **Tool pruning** to **Only
propose** in the plugin's settings to approve each list first, or to **Off** to
only watch. The turns and quiet time it waits for, and tools it must never
propose, are settings there too. Giving a tool back keeps it: it is not turned
off again unless you apply it by name.

### TokenEconomizer's micro-skills

TokenEconomizer's micro-skills learn short facts about each project's
environment from its turns: if agents in a project keep finding `pytest`
missing and running the tests through `python -m pytest`, that becomes one
line ("`pytest …` fails here with command not found; `python -m pytest …`
works"). Once a fact has recurred often enough, a new conversation in the
project is told it up front, so its agent skips the failing first attempt. A
fact the evidence turns against -- the plain command starts working -- stops
being stated on its own.

Learning is per project and needs no model. It is off until you turn it on:
under the plugin's **Settings**, set **Micro-skills** to **Learn environment
facts**. Two settings there bound what a new conversation is told: **Most
facts stated** and the facts' **token budget**.

A project starts out knowing nothing. To have it learn from the threads it
already has, also turn on **Learn from earlier threads** there. The first
conversation in a project that has learned nothing yet then starts reading the
project's earlier threads in the background, oldest first, and the
conversations after it are told what they taught. It asks no model and says
nothing in any thread. **Earlier threads from the last (days)** and **Most
earlier threads** bound what it reads. A project that already learned from its
own turns is left as it is. Turning the setting off stops a read under way, and
turning it back on resumes it where it stopped.

Set **Micro-skills** to **Learn and ask a model** to also have your text
generation model propose facts the turns alone would not show, such as a build
step the tests need first. Every few turns (**Turns between proposals**) it
reads a digest of the project's recent turns -- commands, error lines and file
names, never file contents -- and each fact it proposes comes with a check
TokenEconomizer runs itself. A fact is kept only if that check holds on two of
the turns the model cites, and is stated only once later turns keep bearing it
out. Each proposal costs a model call; the plugin's status counts them and
their tokens. Its facts are listed, dropped and restored like the others.

A project whose saved micro-skills cannot be read is held rather than started
afresh: nothing is learned or stated there until the file reads again. The
plugin's page marks the project held, says why and names the file; repair or
remove it, then click **Read again** there.

### TokenEconomizer's page

On the desktop, TokenEconomizer has a tab of its own. It shows, for one machine
at a time:

- what the loop guard did lately, with a way to open each thread;
- a project's facts, each with how many turns confirmed it and how often it
  fires once stated. **Drop** keeps a fact from being stated or learned again
  until you **Restore** it. **Forget** clears what the project learned (dropped
  facts stay dropped) and, with **Learn from earlier threads** on, reads its
  earlier threads again; the page shows how far that read got and what it left
  out;
- each project's tools per agent: those turned off (before the MC last
  restarted too), proposed and given back, with how long each went unused. **Apply proposal** or **Turn off** applies
  them, **Give back** returns them.

Tool pruning turns nothing off for a project while a thread's turns it heard
only in part cannot be read back: the page names those threads, and each new
conversation in the project tries again. A thread moved to another machine is
listed apart and holds nothing off. If tool uses saved earlier cannot be read,
pruning is held for that agent until you apply or give back its tools, or
change **Tool pruning** in **Settings › Plugins › TokenEconomizer**, where all
of its settings are.

### CLIProxyAPI

CLIProxyAPI routes Claude and Codex through
[CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI), a proxy that signs in
to several Claude or Codex subscriptions and takes turns between them, or sends your
own API keys upstream. Turned on, it runs the proxy on the machine, listening on
127.0.0.1 only, and adds **Claude via CLIProxyAPI** and **Codex via CLIProxyAPI**
to **Settings › Providers**. Agents you start with those use the proxy, and so can
[reviews in a sandbox](code-review.md#reviews-in-a-sandbox); your own Claude and
Codex instances and logins are left as they are. A review sandbox reaches only a
proxy listening on this machine's 127.0.0.1 over http, and only with OpenShell on
Podman: on Docker, or with a proxy you connect to elsewhere, sandboxed reviews need
the API's own key.

To start, turn the plugin on, open its **CLIProxyAPI** tab and click **Sign in to
Claude** or **Sign in to Codex**. Open the address it shows in a browser on any
machine in your cluster and sign in: HAL-C2 listens on `localhost` across the
cluster and finishes the sign-in automatically when the browser redirects back.
If you sign in from a device outside the cluster (or the callback port is busy),
paste the localhost callback address into the backup field and click **Finish**. Sign
in again to add another account. The page also shows what each account and model
used over the last 7 days, the upstream API keys (add or remove them there), and
the proxy's log. What the proxy handed out also shows on **Usage**, beside the
totals rather than in them ([why](usage.md#understand-your-usage)).

- **Which proxy.** The plugin runs the `cli-proxy-api` you set in its settings,
  or the one on PATH, or else downloads CLIProxyAPI 8.1.35, the release it was
  tested with, and checks it against the release's checksums. When a newer
  release is out, the page offers **Update to** it: the plugin downloads and
  checks it while the proxy keeps running, then restarts the proxy on it, and
  keeps running it after restarts. **Back to 8.1.35 (tested)** returns to the
  tested release. A binary set in the settings or on PATH is yours to update; the
  page only says when a newer release is out. To use a proxy you run yourself, set
  **Proxy** to **Connect** and give its address and management key. The key goes
  with every call, so a proxy on another machine needs an `https://` address with a
  valid certificate; `http://` works only for one on this machine.
- **The provider instances are yours to change.** Rename or switch them off and
  the plugin keeps that. Delete one and it stays deleted until you click **Add
  back** on the page. Turn the plugin off or remove it and both leave, your
  changes to them too; turn it on and they come back as the plugin first adds
  them. An instance of your own already under `plugin_cliproxyapi_claude` or
  `plugin_cliproxyapi_codex` stays yours, and the page says it was not added. Each
  machine runs its own proxy and instances: the plugin does not change instances on
  other machines of a cluster.
- **The pickers list what the proxy serves.** Claude and Codex through the proxy
  offer the models its accounts can run, beside those their own CLI lists. In
  Claude, `opus`, `sonnet`, `haiku` and `fable` run the newest version the proxy
  serves; to hold one back, set its variable on the instance, such as
  `ANTHROPIC_DEFAULT_OPUS_MODEL`. The list follows the proxy's accounts; refresh
  the providers' models to read it at once. A session already running keeps its
  model until it next starts.
- **Its port.** Leave **Port** empty and the plugin picks one no other program on
  the machine uses and keeps it, so several MCs on one machine each run their own
  proxy; if something takes it later, the plugin moves to another and the provider
  instances follow. A port you set yourself that another program holds stops the
  proxy with a message saying so: set another, or clear it.
- **A refused management key** (with **Connect**) is not tried again by itself,
  since the proxy locks out an address that keeps failing. Fix the key in the
  plugin's settings, or click **Retry** on the page.
- Errors from the proxy, such as a key it refuses, show its own message.

#### Usage limit hubs

A CLIProxyAPI hub pools many provider accounts. Under **Usage limit hubs** on
the plugin's page, click **Add hub**, choose the machine that will connect to
the hub, and enter its URL and management key (a label is optional; without
one the hub is listed under its host name). The key is kept on that machine
and never shown again.

The hub's accounts appear under **Usage → Limits**, pooled next to the
machine's own providers; the same account reported both ways counts once.
Codex accounts show banked reset credits; select an account and choose **Use
reset** to redeem one through the hub. Switch a hub off to take its accounts
out of Limits without forgetting it, or remove it to delete its key from the
machine; the hub itself is untouched either way. Adding the same address
again updates that hub's key and label. For a hub served under a path, enter
the path with the address (`https://example.com/hub`); hubs under different
paths of one host are kept apart.

A hub that can't be read stays listed with the reason: its address isn't
found, nothing answers there, it refuses the key, or its certificate isn't
trusted. A hub with a certificate from a private authority is read once the
machine that connects to it trusts that authority. HAL-C2 doesn't follow a
redirect with your key, so enter the address the hub redirects to.

The proxy the plugin runs or connects to needs no hub: while the plugin is on,
its Codex and Claude accounts appear in Limits as **CLIProxyAPI**, and its
reset credits are redeemed through it. A hub at that same address is not read
twice. When the proxy is down, **CLIProxyAPI** is listed with the reason.

A hub only supplies usage information. To send agent requests through it,
use the plugin's **Claude via CLIProxyAPI** and **Codex via CLIProxyAPI**
instances above, pointing the plugin at that proxy. When every account of
the hub is out of usage, a thread stopped by that limit says when the first
of them is back and can resume then. Hubs you added in **Settings ›
Providers** before they moved here are kept: the first time the plugin runs,
they become its hubs with their labels and keys.

## Connect Slack for plugins

Plugins on an MC reach Slack through that MC's one Slack connection, and only
those you allowed to read or write Slack when you turned them on. To connect it:

1. In **Settings › Integrations › Slack**, choose the environment and click
   **Copy app manifest**.
2. At [api.slack.com/apps](https://api.slack.com/apps), create an app from that
   manifest and install it to your workspace. It uses Socket Mode, so the MC
   needs no public address.
3. Under the app's **Basic Information**, add an app-level token with the
   `connections:write` scope.
4. Paste the bot token (`xoxb-…`) and the app token (`xapp-…`) into
   **Settings › Integrations › Slack** and click **Connect**. Both must come
   from the same app; the MC refuses tokens from two.

The MC keeps the tokens in its secret store and does not show them again;
**Disconnect** forgets them. The connection comes back on its own after a
network drop, a Slack outage or a restart. Invite the bot to the channels a
plugin should post in. Each environment needs a Slack app of its own: two MCs on one app would
split its events. A plugin that answers a slash command names it in its
settings; add that command to your Slack app yourself.
