# Plugins

Each folder here is an MC plugin package: an ordinary plugin that needs nothing
from this repository but the plugin API. Copy a folder into an MC's `plugins`
folder to install it, or start your own from one of them.

| Plugin                                | What it does                                                                                                                                                         | Uses                                                          |
| ------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------- |
| [code-review](code-review/)           | An agent reviews pull requests; you decide what reaches GitHub.                                                                                                      | pull requests, threads, agent tools                           |
| [planner](planner/)                   | A plan of tasks and milestones as a Gantt chart, board or list; agents propose changes to it.                                                                        | issues and boards, pull requests, threads, Slack, agent tools |
| [issue-tracker](issue-tracker/)       | A triage queue over GitHub issues; agents prioritise, ask for follow-up and summarise, and you apply.                                                                | issues, threads, agent tools                                  |
| [maintenance](maintenance/)           | Scheduled maintenance by the maintain skill; you decide whether its branch becomes a pull request.                                                                   | pull requests, threads, agent tools                           |
| [token-economizer](token-economizer/) | Spends fewer tokens on the same work: redirects an agent stuck in a loop, and turns tools a project never uses off at the next conversation.                         | turns, threads, runs, text generation                         |
| [office](office/)                     | Your threads as people in a pixel-art office: who works, waits, talks to whom and asks you something.                                                                | threads, turns                                                |
| [memory](memory/)                     | Memory every agent shares, whatever its provider; outside content waits for your approval.                                                                           | agent tools, turns, projects, threads                         |
| [web-push](web-push/)                 | Carries the MC's alerts to the phones registered for push, encrypted for each phone, through its UnifiedPush distributor.                                            | push registrations, flows                                     |
| [cliproxyapi](cliproxyapi/)           | Runs CLIProxyAPI and routes Claude and Codex through it: several subscriptions taking turns, or your own API keys. Its hubs pool their accounts' limits into Limits. | provider instances, usage limit sources                       |
| [browser-import](browser-import/)     | Imports cookies from a browser already installed on the machine into a HAL-C2 browser profile.                                                                       | browser profiles                                              |
| [observability](observability/)       | Monitor your own HAL-C2: a resource monitor page, and OTLP export of client trace spans to a collector of yours.                                                     | trace spans, resource samples                                 |
| [dictation](dictation/)               | Voice input: a microphone beside the composer, and this machine transcribing recordings devices send it, with a program you name.                                    | speech backend, composer                                      |
| [snapshot](snapshot/)                 | Snap Shot, bundled with every MC: a global shortcut captures the window in front into your draft. The desktop app does the capturing.                                | global shortcuts, drafts                                      |
| [github](github/)                     | GitHub hosting: pull request list, review, checks, stacks, actions and thread wakes (bundled, on by default).                                                        | git host                                                      |
| [forgejo](forgejo/)                   | Forgejo hosting: pull request list, review and thread wakes (bundled, on by default).                                                                                | git host                                                      |
| [theme-editor](theme-editor/)         | Making your own themes: create, edit, duplicate, import, export and remove them, picking colours off the app. Bundled and on.                                        | this device's themes                                          |
| [devices](devices/)                   | The iOS Simulators and Android Emulators on the machine, beside a thread; agents drive the same device where you allow it. Bundled with every MC.                    | agent tools, threads                                          |
| [grok](grok/)                         | The Grok provider: runs the local Grok CLI as an ACP agent, off until enabled.                                                                                       | provider adapter                                              |
| [cursor](cursor/)                     | The Cursor provider: runs Cursor through the Cursor SDK behind ACP, off until enabled.                                                                               | provider adapter                                              |
| [antigravity](antigravity/)           | The Antigravity provider: Google's ACP agent from a runtime HAL-C2 installs, off until enabled.                                                                      | provider adapter                                              |
| [pi](pi/)                             | The Pi provider: runs the Pi coding agent you install yourself over its RPC mode, off until enabled.                                                                 | provider adapter                                              |
| [muse](muse/)                         | The Muse Code provider: runs your Muse Code install and login over its host protocol, off until enabled.                                                             | provider adapter                                              |
| [opencode](opencode/)                 | The OpenCode provider: runs your OpenCode install over ACP, with a server it spawns or one you name, off until enabled.                                              | provider adapter                                              |
| [acp-registry](acp-registry/)         | Agents from the official ACP Registry: add one by its registry id and HAL-C2 installs and runs it over ACP.                                                          | provider adapter                                              |
| [ljos-studio](ljos-studio/)           | Ljós Studio's design tools for every provider's agents, and a page of a project's tokens, comment pins and decks. Bundled, off until enabled.                        | agent tools, projects, threads                                |

## Writing one

A package is a `plugin.json`, an `mc/` folder with the Elixir that runs on the MC,
a `ui/` folder with one self-contained QML file per part, and `assets/`. How a
plugin is written, what it may ask for and what each part gets is in
[docs/user/plugins.md](../docs/user/plugins.md#write-a-plugin); the behaviour of
the plugin host itself is in [features/plugins/](../features/plugins/).

While you write one, install it in a scratch MC (`mise run plugins:install <id>`
puts it there and has the MC look again) and check that the `mc/` code compiles
without enabling it, which would grant everything it asks for: **Check that it
compiles** in Settings → Plugins, or `POST /api/plugins/<id>/compile` with a
token holding `access:write` and `terminal:operate` (the MC's own token does), which answers 200, or 422 with each error's file, line and
message. Compiling runs the module bodies, so the check
runs in a VM of its own that grants and keeps nothing; what the code writes to
disk as it compiles stays written.

What the MC lends a plugin, each behind a permission the user grants:

- the MC's projects and agents, and threads it starts and reads;
- pull requests, issues, milestones and GitHub Projects boards, through the
  machine's `gh` login;
- the MC's Slack connection: posting as the bot, and hearing mentions, replies and
  slash commands;
- tools for agents, offered in HAL-C2's MCP server;
- the user's browser profiles, to write cookies into (never to read back);
- a data folder of its own, and topics its UI parts watch.

The packages here use all of it, and their tests show how to test a plugin:
MC scenarios in `features/`, run from `apps/server-ex` with
`mise exec -- mix features <globs relative to features/>`, and the desktop drawing
the QML against a fake of the MC part in `tst_Features`.
