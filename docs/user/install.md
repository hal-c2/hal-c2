# Install HAL-C2

HAL-C2 runs coding agents on your computer and lets you control them from its
desktop, terminal, or phone app. The MC (mission control) is the server that
runs the agents and keeps your threads; set it up on the machine where the
agents will work first.

## Requirements

You need an installed, authenticated provider before starting a thread. You can
launch HAL-C2 and configure providers afterwards.

## Command line

Each release publishes the MC as a single file for macOS on Apple Silicon
(`darwin-arm64`) and for Linux on x86_64 (`linux-x64`) and arm64 (`linux-arm64`).
Download `hal-c2-mc-<version>-<platform>` from the `v<version>` release on
[GitHub Releases](https://github.com/hal-c2/hal-c2/releases), where it sits
beside its `.sha256` checksum and `.minisig` signature. It needs no Erlang or
Elixir. Make it executable and run it:

```bash
chmod +x hal-c2-mc-<version>-<platform>
./hal-c2-mc-<version>-<platform>
```

The first run unpacks the MC into HAL-C2's data directory and starts it; every
run after that starts the version the MC last moved to. It listens on
`127.0.0.1:3790`.

| Task                                             | Command                                      |
| ------------------------------------------------ | -------------------------------------------- |
| Start the MC in the terminal                     | `./hal-c2-mc-<version>-<platform>`           |
| Keep it running in the background (macOS, Linux) | `./hal-c2-mc-<version>-<platform> install`   |
| Inspect the background service                   | `./hal-c2-mc-<version>-<platform> status`    |
| Restart the background service                   | `./hal-c2-mc-<version>-<platform> restart`   |
| Print a link that pairs a client with this MC    | `./hal-c2-mc-<version>-<platform> pair`      |
| Stop and remove the background service           | `./hal-c2-mc-<version>-<platform> uninstall` |

To pair a phone, the terminal app, or another desktop app with the MC, run `pair`
while the MC is running and open the link it prints in the client (it works once,
for five minutes). For a client on another machine, name an address it can reach
(`pair http://<private-ip>:<port>`) or use `pair --tailscale`; see
[Remote access](./remote-access.md#pair-over-a-lan-or-private-network). Use the same
`HAL_C2_HOME` or `HAL_C2_MC_HOME` as the MC if you gave it one, or the matching
`--base-dir` or `--home-dir` flag if you started it with one.

See [Running in the background](./background-service.md) for what the service does.
An MC moves to a newer version from the client's update notice, and passes it on to
the other MCs in its cluster ([Updating HAL-C2](./updating.md)).

There is no Windows or Intel Mac build yet.

To check that a download is the one HAL-C2 published, verify its signature with
[minisign](https://jedisct1.github.io/minisign/) against the public key in
[`release/minisign.pub`](../../release/minisign.pub):

```bash
minisign -V -p minisign.pub -m hal-c2-mc-<version>-<platform>
```

Updates do this check themselves: an MC or desktop app installs a published
release only when it is signed with that key, whether it came from GitHub, the
MC's cache or another MC, and passes one on to its peers only with that
signature. A bundle an operator sends an MC by hand (`mix hal_c2.upgrade`)
needs no signature, since sending one already takes access to that MC. Such a
build from a checkout has a `-local.` version and reaches the cluster's other
MCs unsigned; an unsigned bundle of a published version stays on the MC it
was sent to.

## Where HAL-C2 keeps its files

HAL-C2 follows the XDG Base Directory layout on every platform, macOS included,
and keeps four kinds of files apart:

| Kind   | What it holds                                                      | Linux and macOS         | Windows                       |
| ------ | ------------------------------------------------------------------ | ----------------------- | ----------------------------- |
| config | Settings, keybindings, themes, and your desktop shell              | `~/.config/hal-c2`      | `%APPDATA%\hal-c2\config`     |
| data   | Threads and projects, secrets, attachments, and new worktrees      | `~/.local/share/hal-c2` | `%LOCALAPPDATA%\hal-c2\data`  |
| state  | Logs and service state                                             | `~/.local/state/hal-c2` | `%LOCALAPPDATA%\hal-c2\state` |
| cache  | Downloaded tools and anything else HAL-C2 can fetch or build again | `~/.cache/hal-c2`       | `%LOCALAPPDATA%\hal-c2\cache` |

To back up HAL-C2, copy its config and data directories. Deleting the cache
directory loses nothing you made. The HAL-C2 MC keeps its own files in an
`elixir` directory inside each of these.

Set `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_STATE_HOME`, or `XDG_CACHE_HOME` to
an absolute path to move one kind. Set `HAL_C2_HOME` to keep all four under one
directory instead, as its `config`, `data`, `state`, and `cache` subdirectories.
`HAL_C2_MC_HOME` does the same for the MC alone, without the `elixir` level.

The MC command takes the same choice as a flag, which wins over both variables:
`--base-dir <dir>` works like `HAL_C2_HOME` and `--home-dir <dir>` like
`HAL_C2_MC_HOME`. Give it when starting the MC (`./hal-c2-mc-<version>-<platform>
--home-dir ~/hal-c2-test`) or to `install`, and the background service keeps it; `status`, `restart` and
`uninstall` find it in the installed service. Every other MC command (`pair`, `cluster`,
`threads`, `doctor`, `project`, `openshell`) takes the flags too: give them the one
you started the MC with, or they act on the default home.

Agents' temporary files go in `tmp` inside the MC's cache directory, not your
machine's `/tmp`. Each thread has its own folder, removed once the thread is
deleted or has been idle for a week. To keep them on another disk or change how
long they stay, use Settings › Storage. The folder there is per machine; setting
`HAL_C2_TMPDIR` in the environment of an MC you start yourself gives the default
when it is blank. An agent that writes to a literal `/tmp` path still reaches the
machine's `/tmp`.

### Coming from T3 Code

The first time HAL-C2 starts with no data of its own, it copies your projects,
threads, settings, secrets, and logs from T3 Code's `~/.t3` into the directories
above. If you moved T3 Code with `T3CODE_HOME`, it copies from there instead,
and if an earlier HAL-C2 release left a `~/.hal-c2`, from that.

This happens once. HAL-C2 never changes `~/.t3` and never reads it again, so T3
Code keeps working, and changes you make in either app afterwards stay in that
app. Caches and downloaded tools are not copied; HAL-C2 fetches them again when
it needs them.

To bring over threads you made in T3 Code after that, run
`./hal-c2-mc-<version>-<platform> threads import` in a terminal while HAL-C2 is
running. It lists the threads of T3 Code and of an earlier HAL-C2 on this machine;
mark the ones you want with Space and press Enter. Each comes with its subagent
threads, attachments and terminal scrollback, and the old install is only read. If
some of a thread's records are damaged, the rest still comes, and the command tells you
how many it left out and names the first of them.

Worktrees your threads already use stay where they are, such as under
`~/.t3/worktrees`, and keep working. New worktrees go to HAL-C2's data
directory. Keep the old worktrees as long as a thread still works in one of
them.

To start fresh instead, start HAL-C2 the first time with `HAL_C2_NO_MIGRATE=1`.
HAL-C2 remembers the choice and does not copy later either. To copy again, stop
HAL-C2 and delete its data directory and `~/.local/state/hal-c2/migrated-from.json`.
If the copy fails, HAL-C2 starts empty and logs why; your old directory is left
as it was.

## Desktop, terminal, and phone apps

The `v<version>` release also carries the desktop app, HAL-C2 Ljós:
`hal-c2-ljos-<version>-linux-x64.AppImage` and
`hal-c2-ljos-<version>-linux-arm64.AppImage` for Linux, and
`hal-c2-ljos-<version>-macos-arm64.zip` for macOS on Apple Silicon, each with
its `.minisig` signature. On Linux, make the AppImage executable and run it; on
macOS, unzip it and move `HAL-C2 Ljós.app` to Applications. The app carries an
MC, uses the one already running on the same files, and starts its own when
there is none.

The terminal and phone apps have no download yet. To use one, run it from
source: the [README](../../README.md#running-from-source) lists what to install.
Link a phone or another computer to an MC with
[remote access](./remote-access.md).

## Providers

Open **Settings › Providers** in the desktop app, select the environment,
and enable the provider you want. Installation, login, and configuration belong
to that environment's machine, even when you connect from a phone or another
computer.

| Provider    | Install and authenticate                                                                     |
| ----------- | -------------------------------------------------------------------------------------------- |
| Codex       | Install [Codex CLI](https://developers.openai.com/codex/cli), then run `codex login`.        |
| Claude      | Install [Claude Code](https://claude.com/product/claude-code), then run `claude auth login`. |
| Cursor      | Install [Cursor CLI](https://cursor.com/cli), then run `agent login`.                        |
| Grok Build  | Install [Grok Build CLI](https://x.ai/cli), then run `grok login`.                           |
| OpenCode    | Install [OpenCode](https://opencode.ai), then run `opencode auth login`.                     |
| Antigravity | Install and sign in with Google from HAL-C2's provider settings.                             |
| Pi          | Install [Pi](https://pi.dev), then run `pi` once to finish its login or API-key setup.       |
| Muse Code   | Install Muse Code, then run `muse login`.                                                    |

Provider CLIs must be on the server's `PATH`. For Codex, Claude, Grok, OpenCode, Pi
and Muse, a copy installed with [mise](https://mise.jdx.dev) is found without it.
When a machine has several copies of one of these, HAL-C2 runs mise's, or else the
first on the `PATH` that works. The provider's card in **Settings → Providers**
names the copy in use and why another was skipped. To run a particular copy, set its
**Binary path** there.
Cursor's executable is `cursor-agent`, although its login command is
`agent login`. Antigravity can use its managed runtime without a `PATH` entry.

HAL-C2 warns when a provider version has known compatibility problems with your
release. Check **Settings › Providers** on that environment for the recommended
version or range. When its package manager supports installing a specific version,
you can install the recommendation there. Otherwise use the provider's installer
on the environment's machine. An unlisted version is unverified.

When a provider CLI is behind its latest release, its provider card shows the
available version. **Update now** appears only when HAL-C2 can tell which
installer owns the CLI (its own update command, Homebrew, or a global npm, pnpm,
bun, or Vite+ install) and runs that installer. Otherwise update the CLI the same
way you installed it: a CLI from Nix through Nix, and one from MacPorts with the
`sudo port upgrade` command HAL-C2 shows. Homebrew and pnpm installs compare against
the version that installer offers, which can trail the npm release.

Add another provider instance for a separate account or configuration. Each
instance can have its own environment variables, such as API keys or a custom
base URL. Mark secret values as sensitive; after saving, HAL-C2 does not display
their original values.

### Give a slow provider longer to answer

HAL-C2 checks each provider by starting it and waiting a set time for its version,
account and models. On a slow or busy machine a working provider can miss that time and
show as not responding. To wait longer, set the provider's variable to a number of
milliseconds:

| Provider            | Variable                               |
| ------------------- | -------------------------------------- |
| Codex               | `HAL_C2_CODEX_PROBE_TIMEOUT_MS`        |
| Claude              | `HAL_C2_CLAUDE_PROBE_TIMEOUT_MS`       |
| Cursor              | `HAL_C2_CURSOR_PROBE_TIMEOUT_MS`       |
| Grok Build          | `HAL_C2_GROK_PROBE_TIMEOUT_MS`         |
| OpenCode            | `HAL_C2_OPENCODE_PROBE_TIMEOUT_MS`     |
| Antigravity         | `HAL_C2_ANTIGRAVITY_PROBE_TIMEOUT_MS`  |
| Pi                  | `HAL_C2_PI_PROBE_TIMEOUT_MS`           |
| Muse Code           | `HAL_C2_MUSE_PROBE_TIMEOUT_MS`         |
| ACP Registry agents | `HAL_C2_ACP_REGISTRY_PROBE_TIMEOUT_MS` |

Set it in the provider instance's environment variables, or for every instance in
[the service's variables](./background-service.md#environment-variables-for-the-service),
for example `HAL_C2_CODEX_PROBE_TIMEOUT_MS=60000`. It only makes a check wait longer: a
value below the usual time, or one that is not a whole number of milliseconds, changes
nothing. A provider that really is stuck then takes that much longer to show as such.

For provider-specific setup and accounts, see [Codex](./providers-codex.md),
[Claude](./providers-claude.md), [OpenCode](./opencode.md),
[Antigravity](./antigravity.md), [Pi](./pi.md), and
[Muse Code](./muse.md).

## Next steps

- [Working with threads](./thread-sidebar.md): start tasks and organize parallel work.
- [Permission modes](./permission-modes.md): choose when agents ask before acting.
- [Remote access](./remote-access.md): connect from another device.
- [Running in the background](./background-service.md): keep a Linux or macOS host available.
- [Updating HAL-C2](./updating.md): update the app and connected servers.
