# Running HAL-C2 in the background

On Linux, macOS and Windows, HAL-C2 can run as a service for your user so you do not need
to keep a terminal open.

## Manage the service

Download the MC file first ([Install HAL-C2](./install.md#command-line)), then run
these commands on the machine that will host HAL-C2. `<mc>` stands for
`./hal-c2-mc-<version>-<platform>`:

| Task                                     | Command                   |
| ---------------------------------------- | ------------------------- |
| Install and start                        | `<mc> install`            |
| Let other devices on the network pair    | `<mc> install --lan`      |
| Rewrite the service without restarting   | `<mc> install --no-start` |
| Inspect status, version and log location | `<mc> status`             |
| Restart                                  | `<mc> restart`            |
| Stop and remove from startup             | `<mc> uninstall`          |

The service answers only on this machine until you install it with `--lan`. Then
anyone on your local network or tailnet can reach its port, and the pairing code is
all that keeps them out. `<mc> status` says which one the service does, and an
`install` without `--lan` takes it off the network again. `--no-start` leaves a
running service on the version it runs, which `status` reports as `restart-pending`.

`install` leaves the service alone while an update from a client is still restarting it,
and when the service last ran a newer version than the file you are running, since an
older version may not read what a newer one saved. To move back anyway, run
`<mc> install --allow-downgrade`.

Uninstalling the service leaves your projects, threads, and settings intact.
Running `<mc> install` again repairs a service that `<mc> status` reports as
broken. If the repair fails, the service that ran before it is started again.

You can run `<mc> restart` and `<mc> install` from a terminal or an agent inside
HAL-C2 too. The restart closes that terminal, so check `<mc> status` in a new one.

A service installed by T3 Code or an earlier HAL-C2 release still shows up in
`<mc> status` and can be removed with `<mc> uninstall`. `status` cannot tell whether
other devices reach it. On its next start it copies your data once, as described in
[Coming from T3 Code](./install.md#coming-from-t3-code), and then runs from the new
directories. `<mc> restart` leaves it alone: run `<mc> install` to replace it with the
current release.
A new service uses the [usual directories](./install.md#where-hal-c2-keeps-its-files)
and names `HAL_C2_MC_HOME` or `HAL_C2_HOME` only if one was set when you installed the service.
To keep the service's files somewhere else, install it with
[`--home-dir` or `--base-dir`](./install.md#where-hal-c2-keeps-its-files)
(`<mc> install --home-dir <dir>`); the service starts with that flag. `status`,
`restart` and `uninstall` read it from the installed service, so they need no flag.
Run with a flag or `HAL_C2_MC_HOME` that names another home, they leave a service
that serves a different home alone and say how to name it.
Give a repairing `install` the same flag again: without it, `install` moves the
service back to the usual directories.

An MC moves to a newer version from the client's update notice, which installs it
and restarts the service when it has to. Agents keep working through a restart and
the MC picks them up again when it is back; an agent it cannot reconnect to has its
turn interrupted. A restart does interrupt terminals and remote clients, and
`<mc> uninstall` stops the agents too. Follow [Updating HAL-C2](./updating.md) to
match a remote client's version.

### Environment variables for the service

The service takes little more than its `PATH` from your login shell, and adds the folders
on the `PATH` of the terminal you install it from. If it does not find an agent's command,
run `<mc> install` again in a terminal that does. Give it other
variables, such as a proxy, in a file named `service.env` in HAL-C2's config folder:
`~/.config/hal-c2/elixir/service.env`, or `<dir>/config/service.env` with
`--home-dir <dir>`. Installing and updating leave the file alone, and a change takes
effect at the next `<mc> restart`.

```sh
HTTPS_PROXY=http://proxy.example:3128
HAL_C2_MC_PORT=3800
CA_CERT="-----BEGIN CERTIFICATE-----
...
-----END CERTIFICATE-----"
```

A quoted value may span lines. The service's own `PATH`, its home and the address it
answers on cannot be set there; use `--home-dir` and `--lan` for the last two. Nor can
variables that choose a folder, such as `HOME`, `XDG_DATA_HOME` or `HAL_C2_TMPDIR`; the
folder for temporary files is in Settings › Storage.

## Keep the computer awake while agents work

While an agent works, HAL-C2 keeps the computer it runs on from going to sleep on its
own, on Linux with systemd and on macOS. The computer may sleep again a minute after the
last agent finishes or stops to wait for your answer. The screen still turns off and
locks as you set it.

To let it sleep during agent work, turn off **Settings › General › Keep awake while
agents work** (in the terminal, on the **Background activity** page). The setting belongs
to each machine.

To put the computer to sleep yourself while agents work:

- **On macOS**, choose Sleep or close the lid as usual.
- **On Linux**, turn the setting off or stop the agents first. Until then the system
  refuses, or asks for an administrator's password; `systemctl suspend` in a terminal
  names HAL-C2 as the reason. Closing a laptop's lid still puts it to sleep where systemd
  handles the lid, unless `LidSwitchIgnoreInhibited=no` is set in `logind.conf`. A desktop
  that handles the lid itself, as KDE Plasma does, may refuse that too.

On Linux, an MC you started over SSH cannot keep the computer awake while somebody is
logged in at its screen. The background service can, when it runs as that person.

## Drive threads from a script

With the MC running, scripts and terminals on the same machine can start and follow
threads. Run these in a folder of one of your projects, or name the folder with `start`'s
`--project "~/My Project"`:

| Task                                  | Command                                  |
| ------------------------------------- | ---------------------------------------- |
| Start a thread and print its id       | `<mc> thread start "Find the slow test"` |
| Queue a message behind a running turn | `<mc> thread send <id> "Now fix it"`     |
| Wait for the thread's run to end      | `<mc> thread wait <id>`                  |

A started thread uses the project's default model and mode, never more than the
access `start` is given: `--access supervised`, `auto-accept` or `full` (the default).
`wait` prints the reply and exits 0, prints the error and exits 1 when the run failed
or was stopped, and exits 2 when the thread waits for your answer. Each command signs
in for its own length only.

## Platform support

Linux needs systemd user services. Setup enables lingering so HAL-C2 starts at
boot and keeps running after logout. If this needs administrator permission,
setup prints a recovery command before changing the service.

macOS starts the service when you log in and stops it when you log out. Keep the
Mac logged in and awake for unattended remote access (it stays awake on its own only
[while agents work](#keep-the-computer-awake-while-agents-work)). Installing over SSH while
nobody is logged in at the Mac's screen can fail at the final start step; the
service is still installed and will start at the next login.

Windows starts the service when you log in, as a Task Scheduler task.

Where no service can run, such as on Linux without systemd user services,
`<mc> install` says so and prints the command that runs the MC in a terminal
instead, with the `--home-dir` and `--lan` you gave it.

## Troubleshooting

Start with `<mc> status` on the host. It prints the log path and, on Linux,
checks whether the installed service is running, enabled, and allowed to survive
logout.

To have a coding agent look into a problem, run `<mc> triage` on the machine. It
writes the machine's facts and a triage playbook under HAL-C2's state folder
(`triage/`) and opens Claude Code or Codex with them; pick one with
`--agent claude|codex` and a model with `--model`. The agent asks what went
wrong, reads the source of your installed version, changes nothing and files a
report only once you agree to its text. Without either agent installed, the
command prints where it wrote `prompt.md` and `context.md`, to paste into any
agent.

If it stops when your SSH session closes, check for `linger-disabled`. An
administrator can enable lingering with:

```sh
sudo loginctl enable-linger "$(id -un)"
```

Over SSH, allow sudo to prompt:

```sh
ssh -t your-server 'sudo loginctl enable-linger "$(id -un)"'
```

Then retry service setup as your normal user. Run only the `loginctl` command
with sudo; running HAL-C2 as root creates a separate installation. Without administrator access, run the MC file in a terminal and keep
that session open.

| Status problem                          | Next step                                                                                                                      |
| --------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| `linger-unavailable`                    | Run `loginctl show-user "$(id -un)" --property=Linger` and check that systemd-logind is available.                             |
| `user-manager-unavailable`              | Run `systemctl --user status` in a login session for the service user; check your distribution's systemd user-session support. |
| `service-disabled` or `service-stopped` | Read the log and `systemctl --user status hal-c2.service`, then use the repair command printed by HAL-C2.                      |
| `restart-pending`                       | A newer version is installed but the service still runs the previous one. Run `<mc> restart`.                                  |

When less than 64 MiB is free where HAL-C2 keeps its data, the service waits for space
before it starts the MC, and its log says so. Free some and it starts within half a
minute.

On Linux, a service that stays `activating` is waiting for another MC that uses
the same files, such as the desktop app's or a previous one still stopping.
`systemctl --user status hal-c2.service` names its process. The service comes up
once that MC stops.

On macOS, check **System Settings › General › Login Items** if the service no
longer starts at login. If agent work cannot access Desktop, Documents, or
Downloads, it may need Full Disk Access for the executable listed in
`ProgramArguments` in
`~/Library/LaunchAgents/io.github.halc2.service.plist`.

The service uses the SSH agent your login shell names, if it names one. Without
one, an SSH key with a passphrase cannot reach your remotes from it. GitHub still works when the GitHub CLI is signed in
(`gh auth login`): HAL-C2 and its agents reach `git@github.com:` remotes over HTTPS
with that sign-in, even if your own git config sends all of `https://github.com/`
to SSH or a mirror. A rule of yours for one owner, such as `https://github.com/acme/`,
still applies: an `insteadOf` rule applies to fetches, and a `pushInsteadOf` rule to pushes.
Signing in or out later takes effect when HAL-C2 next starts or updates.

Where an SSH agent is running and GitHub accepts SSH from that machine, HAL-C2
leaves git on SSH instead, and the GitHub CLI's sign-in still answers for
`https://github.com/` remotes. It checks when it starts or updates, without holding
up either; if GitHub cannot be reached then, git stays on SSH if it was on it and
goes over HTTPS otherwise. If a
push that changes a workflow is refused for a missing `workflow` scope and you push
with the GitHub CLI's sign-in, run `gh auth refresh -s workflow` on that machine.
