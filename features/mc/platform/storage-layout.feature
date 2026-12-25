# Sources:
#   https://github.com/pingdotgg/t3code/pull/25604
#   XDG Base Directory specification (https://specifications.freedesktop.org/basedir-spec/latest/)
#   https://wiki.archlinux.org/title/XDG_Base_Directory
#   packages/shared/src/devHome.ts (resolveHalC2Home, resolveWorktreeHalC2Home: a worktree's .hal-c2 outranks HAL_C2_HOME)
#   scripts/dev-runner.ts (--home-dir, worktree .hal-c2, dev and userdata profiles)
#   apps/server/src/config.ts (deriveServerPaths: settings, database, attachments, logs, caches)
#   apps/server/src/cli/config.ts (--base-dir, a dev URL picks the dev profile)
#   apps/server/src/cli/pair.ts (probes both profiles)
#   apps/server-ex/lib/mix/tasks/hal_c2.pair.ex (finds the running MC; --release names the installed one)
#   apps/server/src/device/SshDeviceHost.ts, packages/ssh/src/tunnel.ts (ssh-launch on remote hosts)
#   apps/server-ex/config/config.exs (the hal-c2-dev profile for a dev MC)
#   apps/server-ex/config/runtime.exs (HAL_C2_MC_HOME, HAL_C2_HOME)
#   apps/server-ex/rel/env.sh.eex (the release's home)
#   apps/server-ex/lib/mix/tasks/hal_c2.server.ex, apps/server-ex/rel/overlays/bin/hal-c2-data-dir (--home-dir, --base-dir)
#   apps/server-ex/README.md (Run, Release: where the MC keeps its state)
#   apps/server-ex/lib/hal_c2/subprocess/orphans.ex (the pids of its programs)
#   apps/desktop-qt/src/StoragePaths.cpp, apps/desktop-qt/src/main.cpp (--home-dir, --dev, shell config dir, web profile, --base-dir for the hosted server)
#   mise-tasks/desktop/_default (`mise run desktop` starts the shell with --dev)
#   packages/shared/src/desktopAppControlSocket.ts, apps/desktop/src/app/DesktopAppActivation.ts (desktop app control socket)
#   apps/desktop/src/wsl/DesktopWslEnvironment.ts (wsl-runtime inside a distro)
#   apps/tui/src/shellConfigDir.ts (HAL_C2_TUI_SHELL_DIR, config/shell/tui)
#   docs/internals/glossary.md (HAL-C2 home)
#   docs/internals/desktop-qt.md (web engine profile, shell directory)
#   docs/operations/development.md (State and ports)
#   docs/user/install.md (Coming from T3 Code)
#   https://github.com/pingdotgg/t3code/pull/15009
#   https://github.com/pingdotgg/t3code/pull/30689
#   https://github.com/pingdotgg/t3code/pull/36518

Feature: Where HAL-C2 keeps its files
  HAL-C2 follows the XDG Base Directory layout on every platform. Settings, data the
  user cannot get back, logs and runtime state, and re-downloadable caches each live
  in their own base directory, in a directory named "hal-c2". There is no "~/.hal-c2"
  and no "~/.t3"; those are only read once, by the migration.

  One variable, HAL_C2_HOME, or a command-line root, puts everything under a single
  directory instead. There is no HAL-C2 variable for a single kind; the XDG variables
  are how a user moves one kind.

  # The Electron desktop app's own browser profile stays where Electron keeps it, in
  # "hal-c2" (or "hal-c2-dev") under the platform's application data directory.

  Rule: Each kind of file has one base directory

    @mc
    Scenario Outline: With nothing configured each kind uses its platform default
      Given a <platform> user with no XDG variables and no HAL-C2 home configured
      When HAL-C2 starts
      Then its <kind> directory is "<path>"

      Examples:
        | platform | kind    | path                        |
        | Linux    | config  | ~/.config/hal-c2            |
        | Linux    | data    | ~/.local/share/hal-c2       |
        | Linux    | state   | ~/.local/state/hal-c2       |
        | Linux    | cache   | ~/.cache/hal-c2             |
        | Linux    | runtime | ~/.local/state/hal-c2       |
        | macOS    | config  | ~/.config/hal-c2            |
        | macOS    | data    | ~/.local/share/hal-c2       |
        | macOS    | state   | ~/.local/state/hal-c2       |
        | macOS    | cache   | ~/.cache/hal-c2             |
        | macOS    | runtime | ~/.local/state/hal-c2       |
        | Windows  | config  | %APPDATA%\hal-c2\config     |
        | Windows  | data    | %LOCALAPPDATA%\hal-c2\data  |
        | Windows  | state   | %LOCALAPPDATA%\hal-c2\state |
        | Windows  | cache   | %LOCALAPPDATA%\hal-c2\cache |
        | Windows  | runtime | %LOCALAPPDATA%\hal-c2\state |

    @mc
    Scenario: macOS keeps nothing in the Library folder
      Given a macOS user with no XDG variables and no HAL-C2 home configured
      When HAL-C2 starts and saves its settings
      Then nothing is written under "~/Library/Application Support"

    @mc
    Scenario Outline: An XDG variable moves its kind on every platform
      Given a <platform> user with <variable> set to "<value>"
      When HAL-C2 starts
      Then its <kind> directory is "<path>"

      Examples:
        | platform | variable        | value             | kind    | path                     |
        | Linux    | XDG_CONFIG_HOME | /xdg/config       | config  | /xdg/config/hal-c2       |
        | Linux    | XDG_DATA_HOME   | /xdg/data         | data    | /xdg/data/hal-c2         |
        | Linux    | XDG_STATE_HOME  | /xdg/state        | state   | /xdg/state/hal-c2        |
        | Linux    | XDG_CACHE_HOME  | /xdg/cache        | cache   | /xdg/cache/hal-c2        |
        | Linux    | XDG_RUNTIME_DIR | /run/user/1000    | runtime | /run/user/1000/hal-c2    |
        | macOS    | XDG_DATA_HOME   | /Volumes/xdg/data | data    | /Volumes/xdg/data/hal-c2 |
        | macOS    | XDG_RUNTIME_DIR | /tmp/xdg-runtime  | runtime | /tmp/xdg-runtime/hal-c2  |
        | Windows  | XDG_CONFIG_HOME | D:\xdg\config     | config  | D:\xdg\config\hal-c2     |
        | Windows  | XDG_CACHE_HOME  | D:\xdg\cache      | cache   | D:\xdg\cache\hal-c2      |

    @mc
    Scenario Outline: An XDG variable that is not an absolute path is ignored
      Given a Linux user with <variable> set to <value>
      When HAL-C2 starts
      Then its <kind> directory is "<path>"

      Examples:
        | variable        | value           | kind    | path                  |
        | XDG_DATA_HOME   | ""              | data    | ~/.local/share/hal-c2 |
        | XDG_DATA_HOME   | "share"         | data    | ~/.local/share/hal-c2 |
        | XDG_CONFIG_HOME | "./config"      | config  | ~/.config/hal-c2      |
        | XDG_RUNTIME_DIR | ""              | runtime | ~/.local/state/hal-c2 |
        | XDG_RUNTIME_DIR | "run/user/1000" | runtime | ~/.local/state/hal-c2 |

    @mc
    Scenario Outline: Every directory HAL-C2 creates is private to the user
      Given a Linux user whose <kind> directory does not exist yet
      When HAL-C2 starts
      Then HAL-C2 creates its <kind> directory readable only by the user

      Examples:
        | kind    |
        | config  |
        | data    |
        | state   |
        | cache   |
        | runtime |

    @mc
    Scenario: Secrets stay private inside the data directory
      When HAL-C2 stores a secret for the first time
      Then its "secrets" directory in the data directory is readable only by the user

  Rule: One root can hold every kind

    @mc
    Scenario Outline: HAL_C2_HOME puts every kind under one root
      Given HAL_C2_HOME is "/srv/hal-c2"
      When HAL-C2 starts
      Then its <kind> directory is "<path>"

      Examples:
        | kind    | path               |
        | config  | /srv/hal-c2/config |
        | data    | /srv/hal-c2/data   |
        | state   | /srv/hal-c2/state  |
        | cache   | /srv/hal-c2/cache  |
        | runtime | /srv/hal-c2/state  |

    @mc
    Scenario Outline: HAL_C2_HOME outranks the XDG variables
      Given HAL_C2_HOME is "/srv/hal-c2"
      And <variable> is set to "<value>"
      When HAL-C2 starts
      Then its <kind> directory is "<path>"

      Examples:
        | variable        | value          | kind    | path              |
        | XDG_DATA_HOME   | /xdg/data      | data    | /srv/hal-c2/data  |
        | XDG_RUNTIME_DIR | /run/user/1000 | runtime | /srv/hal-c2/state |

    # A dev MC keeps its state in the hal-c2-dev profile from a worktree too
    # (mc-startup.feature); only the TypeScript dev runner gives a worktree its own root.
    @dropped @mc
    Scenario: A worktree's own directory outranks an ambient HAL_C2_HOME
      Given HAL_C2_HOME is "/srv/hal-c2" in the developer's shell
      When a developer starts HAL-C2 from a linked git worktree
      Then every kind lives under the worktree's ".hal-c2" directory
      And nothing is written under "/srv/hal-c2"

    # The MC's --home-dir keeps its files under the root as HAL_C2_MC_HOME does, and its
    # --base-dir as HAL_C2_HOME does, one "elixir" level down. A flag wins over both.
    @mc
    Scenario Outline: A root named on the command line outranks the worktree and HAL_C2_HOME
      Given HAL_C2_HOME is "/srv/hal-c2" in the developer's shell
      When a developer starts <what> from a linked git worktree with <flag> "/tmp/sandbox"
      Then every kind lives under "/tmp/sandbox"

      Examples:
        | what                   | flag       |
        | the development runner | --home-dir |
        | the server             | --base-dir |

    # `status`, `restart`, `uninstall`, `pair`, `cluster`, `threads`, `doctor`, `project` and
    # `openshell` take the same flags, so they act on the home the MC runs with.
    @mc
    Scenario Outline: The other MC commands act on the home named on the command line
      Given HAL_C2_HOME is "/srv/hal-c2" in the developer's shell
      When an operator runs "doctor" with <flag> "/tmp/sandbox"
      Then the command looks only in "/tmp/sandbox"

      Examples:
        | flag       |
        | --home-dir |
        | --base-dir |

    @desktop
    Scenario: The desktop app's home directory outranks the worktree and HAL_C2_HOME
      Given HAL_C2_HOME is "/srv/hal-c2" in the developer's shell
      When a developer starts the desktop app from a linked git worktree with --home-dir "/tmp/sandbox"
      Then the desktop app and the server it hosts keep every kind under "/tmp/sandbox"

  Rule: Development keeps its own directories

    @mc
    Scenario Outline: A development server with no root uses the development profile
      Given no HAL-C2 home is configured
      When a developer starts a development server from a linked git worktree
      Then its <kind> directory is "<path>"
      And the installed app's "<installed>" is not touched

      Examples:
        | kind   | path                      | installed             |
        | config | ~/.config/hal-c2-dev      | ~/.config/hal-c2      |
        | data   | ~/.local/share/hal-c2-dev | ~/.local/share/hal-c2 |
        | state  | ~/.local/state/hal-c2-dev | ~/.local/state/hal-c2 |
        | cache  | ~/.cache/hal-c2-dev       | ~/.cache/hal-c2       |

    # `mise run desktop` starts the shell this way from every checkout and worktree.
    @desktop
    Scenario: The desktop app a developer builds uses the development profile
      Given HAL_C2_HOME is "/srv/hal-c2" in the developer's shell
      When a developer starts the desktop app from a linked git worktree with --dev
      Then the desktop app keeps its files in:
        | kind   | path                      |
        | config | ~/.config/hal-c2-dev      |
        | data   | ~/.local/share/hal-c2-dev |
        | state  | ~/.local/state/hal-c2-dev |
        | cache  | ~/.cache/hal-c2-dev       |
      And the server it hosts is given no root

    @mc
    Scenario Outline: Under an explicit root there is one profile
      Given <root>
      When a developer starts a development server
      Then its data directory is <path>
      And there is no "dev" or "userdata" level inside it

      # A dev MC has no worktree root (mc-startup.feature).
      @dropped
      Examples: Dropped on the MC
        | root                                         | path                          |
        | the server is started from a linked worktree | the worktree's ".hal-c2/data" |

      Examples:
        | root                                          | path                |
        | the server is given --base-dir "/tmp/sandbox" | "/tmp/sandbox/data" |

      # A dev MC ignores HAL_C2_HOME (only a release reads it).
      @backlog
      Examples: Not yet on the MC
        | root                         | path               |
        | HAL_C2_HOME is "/srv/hal-c2" | "/srv/hal-c2/data" |

    @mc
    Scenario Outline: Pairing finds a running server in either profile
      Given <which> server is running with no HAL-C2 home configured
      When the user runs "hal-c2 pair"
      Then it prints a pairing link for that server

      Examples:
        | which         |
        | the installed |
        | a development |

    @mc
    Scenario: A developer pairs with the installed server while a development one runs too
      Given the installed server is running with no HAL-C2 home configured
      And a development server is running beside it
      When a developer asks a checkout for the installed server's pairing link
      Then it prints a pairing link for that server

    @mc
    Scenario: Pairing the installed server over Tailscale from a checkout reuses its own Serve mapping
      Given the installed server is running with no HAL-C2 home configured
      And Tailscale already serves that server at another loopback address
      When a developer asks a checkout for the installed server's pairing link over Tailscale
      Then it prints a Tailscale pairing link for that server

    @mc
    Scenario: Asking for the installed server's pairing link when it is not running says so
      Given a development server is running with no HAL-C2 home configured
      When a developer asks a checkout for the installed server's pairing link
      Then the developer is told the installed server is not running
      And no pairing token is made

    # Upstream #30689: `t3 pair --base-dir` with no server running for that home said to start
    # one with a command that used the default home, so following it failed the same way.
    @mc @priority-low
    Scenario: Pairing a home with no server running names the start command for that home
      Given no server is running for the HAL-C2 home "/srv/sandbox"
      When the user runs "hal-c2 pair" for the HAL-C2 home "/srv/sandbox"
      Then it says no running server was found
      And the command it suggests to start one names the HAL-C2 home "/srv/sandbox"

    @mc
    Scenario: The installed server's own pair command never pairs with a development server
      Given a development server is running with no HAL-C2 home configured
      When an operator runs the installed server's own pair command
      Then the operator is told the installed server is not running
      And no pairing token is made

    @mc
    Scenario: The installed server's single file never pairs with a development server
      Given a development server is running with no HAL-C2 home configured
      When an operator runs "pair" on the installed MC's command line
      Then the operator is told the installed server is not running

    @mc
    Scenario: The installed server's own pair command pairs with the server of a chosen home
      Given HAL_C2_MC_HOME is "/srv/mc"
      And the server of that home is running
      When an operator runs the installed server's own pair command
      Then it prints a pairing link for that server

    @mc
    Scenario: The installed server's own pair command says so when the server of a chosen home is not running
      Given a development server is running with no HAL-C2 home configured
      And HAL_C2_MC_HOME is "/srv/mc"
      When an operator runs the installed server's own pair command
      Then the operator is told the installed server is not running
      And no store is made at the chosen home

    @mc
    Scenario: The installed server's own pair command pairs with the server of a HAL-C2 root
      Given HAL_C2_HOME is "/srv/hal-c2"
      And the server of that home is running
      When an operator runs the installed server's own pair command
      Then it prints a pairing link for that server

    @mc
    Scenario: A checkout is not told to leave --release out when the server of a chosen home is not running
      Given HAL_C2_MC_HOME is "/srv/mc"
      When a developer asks a checkout for the installed server's pairing link
      Then the developer is told the installed server is not running
      And the developer is not told to leave --release out

    # A checkout's own server ignores HAL_C2_HOME, but the installed server it names is
    # still the one a checkout's --release pairs with.
    @mc
    Scenario Outline: Asking for the installed server's pairing link keeps a chosen home
      Given <variable> is "<home>"
      And the server of that home is running
      When a developer asks a checkout for the installed server's pairing link
      Then it prints a pairing link for that server

      Examples:
        | variable       | home        |
        | HAL_C2_MC_HOME | /srv/mc     |
        | HAL_C2_HOME    | /srv/hal-c2 |

    @mc
    Scenario: A checkout pairs with the installed server though its shell names a HAL-C2 root with no server running
      Given the installed server is running with no HAL-C2 home configured
      And HAL_C2_HOME is "/srv/hal-c2" in the developer's shell
      When a developer asks a checkout for a pairing link
      Then it prints a pairing link for that server

    @mc
    Scenario: A checkout with no server of its own pairs with the server of its HAL-C2 root
      Given HAL_C2_HOME is "/srv/hal-c2"
      And the server of that home is running
      When a developer asks a checkout for a pairing link
      Then it prints a pairing link for that server

    @mc
    Scenario: The installed server's single file pairs with the server of a HAL-C2 root
      Given HAL_C2_HOME is "/srv/hal-c2"
      And the server of that home is running
      When an operator runs "pair" on the installed MC's command line
      Then it prints a pairing link for that server

  Rule: The MC's files are sorted by kind

    Background:
      Given a Linux user with no XDG variables and no HAL-C2 home configured

    # The MC keeps its files under an "elixir" level in each kind so it never collides
    # with the server the desktop app hosts, which uses the same root. The "*" is the scan
    # cache's version: each has a file of its own (features/providers/usage.feature).
    @mc
    Scenario Outline: Each of the MC's files lives in the kind it belongs to
      When a user starts the MC from a release
      Then the MC keeps <what> at "<path>"

      Examples:
        | what                            | path                                              |
        | its settings                    | ~/.config/hal-c2/elixir/settings.json             |
        | its keybindings                 | ~/.config/hal-c2/elixir/keybindings.json          |
        | its themes                      | ~/.config/hal-c2/elixir/themes                    |
        | its database                    | ~/.local/share/hal-c2/elixir/hal-c2.sqlite        |
        | its environment id              | ~/.local/share/hal-c2/elixir/environment-id       |
        | its access token                | ~/.local/share/hal-c2/elixir/access-token         |
        | attachments                     | ~/.local/share/hal-c2/elixir/attachments          |
        | browser captures                | ~/.local/share/hal-c2/elixir/browser-artifacts    |
        | the worktrees it creates        | ~/.local/share/hal-c2/elixir/worktrees            |
        | installed plugins               | ~/.local/share/hal-c2/elixir/plugins              |
        | secrets                         | ~/.local/share/hal-c2/elixir/secrets              |
        | provider sign-ins               | ~/.local/share/hal-c2/elixir/provider-auth        |
        | provider data                   | ~/.local/share/hal-c2/elixir/providers            |
        | cluster membership              | ~/.local/share/hal-c2/elixir/cluster              |
        | staged upgrades                 | ~/.local/share/hal-c2/elixir/upgrades             |
        | scheduled tasks                 | ~/.local/share/hal-c2/elixir/scheduled-tasks.json |
        | device hub state                | ~/.local/share/hal-c2/elixir/device               |
        | server, trace and provider logs | ~/.local/state/hal-c2/elixir/logs                 |
        | the pids of its programs        | ~/.local/state/hal-c2/elixir/subprocesses         |
        | downloaded tools                | ~/.cache/hal-c2/elixir/tools                      |
        | the ACP registry                | ~/.cache/hal-c2/elixir/acp-registry               |
        | the Pi cache                    | ~/.cache/hal-c2/elixir/pi                         |
        | the usage scan cache            | ~/.cache/hal-c2/elixir/usage-scan-cache.v*.bin    |
        | model rates for usage           | ~/.cache/hal-c2/elixir/usage-model-rates.json     |
        | temporary files                 | ~/.cache/hal-c2/elixir/tmp                        |

    @mc
    Scenario Outline: HAL_C2_MC_HOME is a root for the MC alone
      Given HAL_C2_MC_HOME is "/srv/mc"
      When the MC starts
      Then the MC keeps <what> at "<path>"

      Examples:
        | what             | path                         |
        | its settings     | /srv/mc/config/settings.json |
        | its database     | /srv/mc/data/hal-c2.sqlite   |
        | its logs         | /srv/mc/state/logs           |
        | downloaded tools | /srv/mc/cache/tools          |

    @mc
    Scenario: HAL_C2_MC_HOME outranks HAL_C2_HOME for the MC
      Given HAL_C2_MC_HOME is "/srv/mc" and HAL_C2_HOME is "/srv/hal-c2"
      When the MC starts
      Then its database is "/srv/mc/data/hal-c2.sqlite"

    @mc
    Scenario: Clearing the cache loses nothing the user made
      Given the MC has threads, settings, provider sign-ins and secrets
      When the user deletes "~/.cache/hal-c2" and restarts the MC
      Then the threads, settings, provider sign-ins and secrets are all still there
      And downloaded tools are fetched again when they are next needed

    @mc
    Scenario: A settings file that is a symbolic link stays one when saved
      Given settings.json is a symbolic link into a dotfiles repository
      When settings are saved
      Then the target file is rewritten and the link remains

    # Upstream #25604: a save through exactly 40 links was refused though the system reads such a path.
    @mc @priority-low
    Scenario Outline: A save follows as many links as the system does
      Given settings.json is reached through a chain of <count> symbolic links
      When settings are saved
      Then <outcome>

      Examples:
        | count | outcome                                               |
        | 40    | the file at the end is rewritten and the links remain |
        | 41    | the save is refused, as reading the path would be     |

    # Upstream #36518: on Linux btrfs filesystems, SQLite database directories suffered severe
    # copy-on-write fragmentation unless the directory was marked No_COW before creating databases.
    @backlog @mc @priority-low
    Scenario: Database directories on btrfs are marked No_COW before SQLite files are created
      Given the MC stores its SQLite databases on a Linux btrfs filesystem
      When the MC prepares its database directories before creating database files
      Then those directories have the btrfs No_COW attribute set so new SQLite files avoid copy-on-write fragmentation

  Rule: The desktop app's and the hosted server's files are sorted by kind

    Background:
      Given a Linux user with no XDG variables and no HAL-C2 home configured

    @desktop
    Scenario Outline: Each of the desktop app's files lives in the kind it belongs to
      When the user starts the desktop app
      Then it keeps <what> at "<path>"

      Examples:
        | what                         | path                              |
        | the user's shell             | ~/.config/hal-c2/shell/shell.qml  |
        | the user's shell theme       | ~/.config/hal-c2/shell/theme.json |
        | the user's extra QML modules | ~/.config/hal-c2/shell/qml        |

      @backlog
      Examples:
        | what                           | path                                   |
        | its desktop settings           | ~/.config/hal-c2/desktop-settings.json |
        | its web profile and page cache | ~/.cache/hal-c2/shell-web              |
        | its logs                       | ~/.local/state/hal-c2/logs             |

    # The server the desktop app hosts. The MC's own files are in the rule above.
    @backlog @desktop
    Scenario Outline: Each of the hosted server's files lives in the kind it belongs to
      When the user starts the desktop app
      Then the server it hosts keeps <what> at "<path>"

      Examples:
        | what                              | path                                          |
        | its settings                      | ~/.config/hal-c2/settings.json                |
        | its keybindings                   | ~/.config/hal-c2/keybindings.json             |
        | its themes                        | ~/.config/hal-c2/themes                       |
        | client settings                   | ~/.config/hal-c2/client-settings.json         |
        | its database                      | ~/.local/share/hal-c2/statev2.sqlite          |
        | attachments                       | ~/.local/share/hal-c2/attachments             |
        | secrets                           | ~/.local/share/hal-c2/secrets                 |
        | its environment id                | ~/.local/share/hal-c2/environment-id          |
        | saved environments                | ~/.local/share/hal-c2/saved-environments.json |
        | the connection catalog            | ~/.local/share/hal-c2/connection-catalog.json |
        | browser captures                  | ~/.local/share/hal-c2/browser-artifacts       |
        | Snap Shots                        | ~/.local/share/hal-c2/snap-shots              |
        | provider data                     | ~/.local/share/hal-c2/providers               |
        | device hosts and device tools     | ~/.local/share/hal-c2/device                  |
        | ACP provider sign-ins             | ~/.local/share/hal-c2/acp-auth                |
        | the worktrees it creates          | ~/.local/share/hal-c2/worktrees               |
        | installed CLI versions            | ~/.local/share/hal-c2/runtime                 |
        | database backups                  | ~/.local/share/hal-c2/runtime/db-backup       |
        | server, trace and provider logs   | ~/.local/state/hal-c2/logs                    |
        | terminal logs                     | ~/.local/state/hal-c2/logs/terminals          |
        | the running server's record       | ~/.local/state/hal-c2/server-runtime.json     |
        | the anonymous id                  | ~/.local/state/hal-c2/anonymous-id            |
        | service state and restart markers | ~/.local/state/hal-c2/service-state.json      |
        | triage reports                    | ~/.local/state/hal-c2/triage                  |
        | provider status                   | ~/.cache/hal-c2/provider-status               |
        | pull request data                 | ~/.cache/hal-c2/pull-requests                 |
        | native app icons                  | ~/.cache/hal-c2/native-app-icons              |
        | the ACP registry                  | ~/.cache/hal-c2/acp-registry                  |
        | the Pi cache                      | ~/.cache/hal-c2/pi                            |
        | the model manifest                | ~/.cache/hal-c2/model-manifest.json           |
        | model rates for usage             | ~/.cache/hal-c2/usage-model-rates.json        |
        | the usage scan cache              | ~/.cache/hal-c2/usage-scan-cache.json         |
        | downloaded tools and binaries     | ~/.cache/hal-c2/tools                         |
        | triage source checkouts           | ~/.cache/hal-c2/source                        |
        | the WSL server tree               | ~/.cache/hal-c2/wsl-server-tree               |

    @desktop
    Scenario Outline: The desktop app's control socket lives in the runtime directory
      Given <runtime>
      When the user starts the desktop app
      Then its control socket is in "<path>"

      Examples:
        | runtime                             | path                  |
        | XDG_RUNTIME_DIR is "/run/user/1000" | /run/user/1000/hal-c2 |
        | XDG_RUNTIME_DIR is not set          | ~/.local/state/hal-c2 |

    @desktop
    Scenario: The desktop app on Windows keeps its named pipe
      Given a Windows user
      When the user starts the desktop app
      Then its control channel is the same named pipe as before

    @tui
    Scenario Outline: The terminal client finds the user's shell in the config directory
      Given <setting>
      When the user runs "hal-c2 tui"
      Then the terminal client loads the user's shell from "<dir>"

      Examples:
        | setting                                  | dir                          |
        | no HAL-C2 home is configured             | ~/.config/hal-c2/shell/tui   |
        | XDG_CONFIG_HOME is "/xdg/config"         | /xdg/config/hal-c2/shell/tui |
        | HAL_C2_HOME is "/srv/hal-c2"             | /srv/hal-c2/config/shell/tui |
        | HAL_C2_TUI_SHELL_DIR is "/opt/tui-shell" | /opt/tui-shell               |

  Rule: Remote hosts and WSL follow the same rules

    # Blocked: needs "The first SSH launch installs the server on the host"
    # (connections/connection-modes.feature) first.
    @backlog @blocked @mc
    Scenario Outline: A host reached over SSH keeps its launch state in its own state directory
      Given a remote host reached over SSH where <setting>
      When HAL-C2 launches a server on that host
      Then the launch state on that host is in "<path>"

      Examples:
        | setting                               | path                                |
        | XDG_STATE_HOME is not set             | ~/.local/state/hal-c2/ssh-launch    |
        | XDG_STATE_HOME is "/var/lib/me/state" | /var/lib/me/state/hal-c2/ssh-launch |

    @desktop @backlog-desktop @priority-low
    Scenario Outline: A WSL distro keeps its runtime state in its own state directory
      Given a WSL distro where <setting>
      When the desktop app starts a server inside that distro
      Then the runtime state inside the distro is in "<path>"

      Examples:
        | setting                               | path                                 |
        | XDG_STATE_HOME is not set             | ~/.local/state/hal-c2/wsl-runtime    |
        | XDG_STATE_HOME is "/var/lib/me/state" | /var/lib/me/state/hal-c2/wsl-runtime |
