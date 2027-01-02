# Sources:
#   https://github.com/pingdotgg/t3code/pull/35006
#   https://github.com/pingdotgg/t3code/pull/37924
#   https://github.com/pingdotgg/t3code/pull/37376
#   https://github.com/pingdotgg/t3code/pull/37125
#   https://github.com/pingdotgg/t3code/pull/37069
#   https://github.com/pingdotgg/t3code/pull/30969
#   https://github.com/pingdotgg/t3code/pull/36647
#   https://github.com/pingdotgg/t3code/pull/29654
#   https://github.com/pingdotgg/t3code/pull/22295
#   https://github.com/pingdotgg/t3code/pull/13359
#   https://github.com/pingdotgg/t3code/pull/19685
#   https://github.com/pingdotgg/t3code/pull/16039
#   https://github.com/pingdotgg/t3code/pull/18669
#   https://github.com/pingdotgg/t3code/pull/13927
#   docs/user/terminal.md
#   https://github.com/pingdotgg/t3code/pull/13673 (settling closes idle shells)
#   docs/internals/terminal-runtime.md
#   packages/contracts/src/terminal.ts (TerminalOpenInput, TerminalSessionSnapshot, DEFAULT_TERMINAL_ID)
#   apps/server-ex/lib/hal_c2/terminal.ex (open, launch context, shell and env selection, labels)
#   apps/server-ex/lib/hal_c2/storage_cleanup.ex (busy? keeps worktrees with a running terminal)
#   apps/server-ex/test/hal_c2/terminal_test.exs
#   apps/server/src/terminal/Manager.ts (resolveShellCandidates, Windows shell order, stripAppImageRuntimeEnv,
#     resolveProviderInstanceTerminalEnvironment, openWithWorkspaceLease)
#   apps/server/src/terminal/Manager.test.ts (zsh prompt marker, provider environment change, worktree on reopen)
#   packages/qml/HalC2/Bricks/TerminalDrawer.qml (terminal.toggle, terminal.resize, focusTerminal)
#   packages/qml/HalC2/Bricks/Workspace.qml (terminal toggle)
#   apps/desktop-qt/src/TerminalController.cpp (launch context, availability)
#   apps/desktop-qt/tests/tst_Scenarios.qml (terminal toggle)
#   features/terminal/drawer.feature (the desktop's launch-context scenarios, run natively)
#   apps/tui/src/components/ChatView.tsx (toggleTerminal, initialTabs)
#   apps/tui/src/components/ThreadTerminalDrawer.tsx
#   apps/web/src/components/ThreadTerminalDrawer.tsx
#   apps/web/src/components/ThreadTerminals.tsx
#   apps/web/src/terminalUiStateStore.ts
#   apps/web/src/terminal/ghostty/surface.ts (a hidden terminal stops drawing)
#   apps/mobile/src/features/terminal/ThreadTerminalRouteScreen.tsx
#   Cross-domain: files/ owns project scripts that run in a terminal; navigation/appearance.feature
#   owns terminal fonts.
#   https://github.com/pingdotgg/t3code/pull/9954
#   https://github.com/pingdotgg/t3code/pull/24156
#   https://github.com/pingdotgg/t3code/pull/24574

Feature: Terminal sessions
  Every thread can run shells on the environment that owns it. The MC owns each shell, so
  a terminal keeps running while no client is looking at it, and every client sees the same one.

  Rule: The MC starts a shell where the thread works

    # Upstream #13927: on Windows a terminal opens its shell before the process reports an id.
    @backlog @shared @priority-low
    Scenario: A terminal opened on Windows shows its shell while the shell is still starting
      Given the user is on Windows
      When the user opens a terminal
      Then a shell is running in the terminal

    @mc
    Scenario: Opening a terminal starts a shell in the requested folder
      Given a thread whose project lives in "/work/app"
      When a client opens the thread's default terminal in "/work/app"
      Then a shell is running in "/work/app"
      And the terminal reports that it started

    @mc
    Scenario: A terminal on a worktree thread starts in the worktree
      Given a thread working in the worktree "/work/app-feature"
      When a client opens a terminal for that thread
      Then the shell starts in "/work/app-feature"
      And the terminal remembers which worktree it belongs to

    @mc
    Scenario: A terminal opens at a default size when the client gives none
      When a client opens a terminal without a size
      Then the shell sees a window of 120 columns and 30 rows

    @mc
    Scenario Outline: The MC picks the user's shell and falls back to common ones
      Given the user's login shell is <login shell>
      When a terminal opens
      Then the shell that runs is <shell>

      Examples:
        | login shell       | shell       |
        | "/usr/bin/fish"   | "fish"      |
        | not set           | "zsh"       |
        | not set, no zsh   | "bash"      |
        | not set, no bash  | "sh"        |

    # Upstream #22295: Bash on macOS started as a plain shell and never read "~/.bash_profile".
    @mc @priority-low
    Scenario: Bash on macOS starts as a login shell
      Given the MC runs on macOS and the user's shell is Bash
      When a terminal opens
      Then Bash starts as a login shell and reads "~/.bash_profile"

    @mc @priority-low
    Scenario Outline: On Windows the MC picks a PowerShell and falls back to the command prompt
      Given the MC runs on Windows with <installed>
      When a terminal opens
      Then the shell that runs is <shell>

      Examples:
        | installed                         | shell                |
        | PowerShell 7                      | "PowerShell 7"       |
        | only Windows PowerShell           | "Windows PowerShell" |
        | neither PowerShell                | "cmd"                |

    # Upstream #37924: an environment variable on the server chooses the shell terminals open, such as
    # Git Bash on Windows.
    @mc @backlog
    Scenario: The MC's environment can choose the shell new terminals open
      Given the MC's environment names "C:\Program Files\Git\bin\bash.exe" as its terminal shell
      When the user opens a terminal
      Then the terminal runs Git Bash as a login shell
      And a worktree's setup script still runs in the shell it always does

    # Upstream #37924: a shell that is unset, blank or cannot start falls back to the usual ones.
    @mc @backlog @priority-low
    Scenario Outline: A terminal shell that cannot be used leaves the usual one
      Given the terminal shell the MC's environment names is <value>
      When the user opens a terminal
      Then the terminal runs the shell the MC picks without it

      Examples:
        | value                        |
        | blank                        |
        | a program that is not there  |

    # Upstream #37376: PowerShell read a program's UTF-8 output in the machine's old code page when it captured or piped it.
    @backlog @mc @priority-low
    Scenario: PowerShell in a terminal keeps non-English output it captures or pipes
      Given the MC runs on Windows whose console code page is 437
      And the terminal's shell is Windows PowerShell
      When the user stores the output of "git log" holding "Привет über" in a PowerShell variable and prints it
      Then the terminal shows "Привет über"
      And "Привет über" piped to a program from PowerShell arrives as written

    @mc
    Scenario: The shell advertises a colour terminal
      When a terminal opens
      Then the shell sees TERM "xterm-256color" and COLORTERM "truecolor"

    # Legacy: apps/server/src/terminal/Manager.test.ts (starts zsh with prompt spacer disabled)
    @mc
    Scenario: A zsh shell does not print a "%" marker after output that lacks a newline
      Given the user's shell is zsh
      When a terminal opens
      Then the shell is started with zsh's partial-line marker turned off

    # Upstream #19685: fish 4.1+ stalled about ten seconds on startup waiting for terminal replies;
    # terminals now add no-query-term to fish_features.
    @mc
    Scenario: A fish shell shows its first prompt without waiting on terminal queries
      Given the user's shell is fish 4.1 or newer
      When a terminal opens
      Then the prompt appears without a ten-second wait or a terminal-query warning
      And fish_features holds "no-query-term" beside any flags the user already set

    # Upstream #19685: an explicit query-term choice in fish_features is kept.
    @mc
    Scenario: A fish shell keeps the user's own choice about terminal queries
      Given the user's environment sets fish_features to "query-term"
      When a terminal opens
      Then the shell sees fish_features as "query-term"

    @mc
    Scenario Outline: The MC keeps its own settings out of the user's shell
      Given the MC runs with <variable> set
      When a terminal opens
      Then the shell does not see <variable>

      Examples:
        | variable                            |
        | PORT                                |
        | ELECTRON_RENDERER_PORT              |
        | ELECTRON_RUN_AS_NODE                |
        | any variable starting with HAL_C2_  |
        | any variable starting with VITE_    |
        | any variable starting with RELEASE_ |
        | ROOTDIR                             |
        | BINDIR                              |
        | EMU                                 |
        | PROGNAME                            |

    # #1866: a release's launcher leads PATH with its own erts-*/bin and bin, whose erl
    # cannot boot outside the release, so the project's erl, mix or elixir would fail.
    @mc
    Scenario: A shell started from an OTP release does not see the release on PATH
      Given the MC runs from an OTP release at "/opt/hal-c2/release"
      And PATH holds "/opt/hal-c2/release/erts-17.1.1/bin:/opt/hal-c2/release/bin" and "/usr/bin"
      When a terminal opens
      Then the shell sees PATH as "/usr/bin"

    @mc
    Scenario Outline: A shell started from an OTP release does not see settings that point into it
      Given the MC runs from an OTP release at "/opt/hal-c2/release"
      And <variable> holds only entries under "/opt/hal-c2/release"
      When a terminal opens
      Then the shell does not see <variable>

      Examples:
        | variable     |
        | MIX_HOME     |
        | MIX_ARCHIVES |
        | ERL_LIBS     |

    @mc
    Scenario Outline: A shell started from an OTP release keeps the user's own Erlang and Mix settings
      Given the MC runs from an OTP release at "/opt/hal-c2/release"
      And a variable named "<variable>" is set
      When a terminal opens
      Then the shell sees "<variable>" unchanged

      Examples:
        | variable   |
        | ERL_AFLAGS |
        | MIX_HOME   |

    # Upstream #13359: shells no longer inherit the terminal multiplexer session the server was started from.
    @mc
    Scenario Outline: A shell does not join the multiplexer session the MC was started from
      Given the MC was started inside a terminal multiplexer that set <variable>
      When a terminal opens
      Then the shell does not see <variable>

      Examples:
        | variable            |
        | TMUX                |
        | TMUX_PANE           |
        | STY                 |
        | WINDOW              |
        | ZELLIJ              |
        | ZELLIJ_SESSION_NAME |
        | ZELLIJ_PANE_ID      |

    # Upstream #13359: only per-session variables are dropped; the user's multiplexer settings pass.
    @mc @priority-low
    Scenario: A multiplexer's own settings still reach the shell
      Given the MC runs with ZELLIJ_CONFIG_DIR set
      When a terminal opens
      Then the shell sees ZELLIJ_CONFIG_DIR

    @mc
    Scenario: A shell started from an AppImage build does not see the AppImage's mount
      Given the MC was started from an AppImage with APPIMAGE, APPDIR, ARGV0 and OWD set
      And PATH holds "/tmp/.mount_hal-c2/usr/bin" and "/usr/bin"
      When a terminal opens
      Then the shell sees none of APPIMAGE, APPDIR, ARGV0 or OWD
      And the shell sees PATH as "/usr/bin"

    @mc
    Scenario Outline: A search path that held only the AppImage's mount is removed from the shell
      Given the MC was started from an AppImage mounted at "/tmp/.mount_hal-c2"
      And <variable> holds only entries under "/tmp/.mount_hal-c2"
      When a terminal opens
      Then the shell does not see <variable>

      Examples:
        | variable             |
        | PATH                 |
        | LD_LIBRARY_PATH      |
        | XDG_DATA_DIRS        |
        | GSETTINGS_SCHEMA_DIR |

    @mc
    Scenario: A shell not started from an AppImage keeps its environment as it is
      Given the MC was not started from an AppImage
      And a variable named "OWD" is set
      When a terminal opens
      Then the shell sees "OWD" unchanged

    @mc
    Scenario: A client adds its own variables to a new shell
      When a client opens a terminal with the variable "APP_ENV" set to "preview"
      Then the shell sees "APP_ENV" as "preview"

    # Upstream #35006: a command in a thread's terminal could not tell which thread it belonged to, as an agent's can.
    @backlog @mc
    Scenario: A terminal's shell knows which thread it belongs to
      Given the MC's own environment and the client both name another thread
      When a client opens a terminal in the thread "t1"
      Then the shell's environment names "t1" as its thread
      And a setup script run for "t1" is told the same

    @mc
    Scenario: A terminal opened for a provider instance runs with that instance's variables
      Given the Codex instance "work" sets the variable "OPENAI_BASE_URL" to "https://gw.example"
      When a client opens a terminal for the provider instance "work"
      Then the shell sees "OPENAI_BASE_URL" as "https://gw.example"
      And the terminal's snapshot does not carry the instance's variables

    @mc
    Scenario Outline: An instance's home folder wins over a home variable in its environment
      Given the <driver> instance "work" has the home folder "~/work-home"
      And the instance also sets <variable> to "~/other"
      When a client opens a terminal for the provider instance "work"
      Then the shell sees <variable> as the expanded "~/work-home"

      Examples:
        | driver | variable          |
        | Codex  | CODEX_HOME        |
        | Claude | CLAUDE_CONFIG_DIR |

    @mc
    Scenario: The default instance of a provider opens a terminal without being configured
      Given no provider instance named "codex" is configured
      When a client opens a terminal for the provider instance "codex"
      Then the shell starts with the MC's own environment

    # Legacy: apps/server/src/terminal/Manager.test.ts (restarts a running terminal when the resolved
    #   provider environment changes)
    @mc
    Scenario: A running provider terminal restarts when its instance's variables have changed
      Given a terminal running for the provider instance "work" with "PROVIDER_SECRET" set to "first-secret"
      And the instance now sets "PROVIDER_SECRET" to "second-secret"
      When a client opens the terminal again
      Then the old shell is replaced by a new one
      And the new shell sees "PROVIDER_SECRET" as "second-secret"

    @mc
    Scenario: Opening a terminal that is already running only resizes it
      Given the thread's default terminal is running in "/work/app"
      When a client opens it again in "/work/app" at 100 columns and 40 rows
      Then the same shell keeps running
      And its window becomes 100 columns and 40 rows

    @mc
    Scenario Outline: Opening a terminal with a different launch context starts a fresh shell
      Given the thread's default terminal is running in "/work/app"
      When a client opens it again with <change>
      Then the old shell is replaced by a new one
      And the scrollback starts empty

      Examples:
        | change                        |
        | the folder "/work/app/web"    |
        | a different worktree          |
        | different extra variables     |

    @mc
    Scenario: Opening a terminal whose shell has ended starts a fresh shell
      Given the thread's default terminal printed "done" and its shell has exited
      When a client opens it again in the same folder
      Then a new shell is running
      And the scrollback starts empty
      And the terminal reports that it restarted

    # Legacy: apps/server/src/terminal/Manager.test.ts (preserves worktree metadata when reopening an
    #   exited session)
    @mc
    Scenario: Opening a terminal whose shell ended on a worktree keeps it on that worktree
      Given the thread's default terminal runs on the worktree "/work/app-feature" and its shell has exited
      When a client opens it again on that worktree
      Then the new shell's snapshot and its started event name the worktree "/work/app-feature"

    @mc
    Scenario: Two clients opening the same terminal at once get one shell
      Given the thread has no terminal "term-2" yet
      When two clients open "term-2" at the same moment
      Then exactly one shell is started
      And both clients are told about that shell

    @mc
    Scenario Outline: A terminal is labelled by its number
      When a client opens the terminal "<id>"
      Then the terminal is labelled "<label>"

      Examples:
        | id          | label       |
        | default     | Terminal 1  |
        | term-2      | Terminal 2  |
        | terminal-7  | Terminal 7  |
        | build-watch | build-watch |

    @mc
    Scenario: A terminal's label is never longer than 128 characters
      When a client opens a terminal whose id is 200 characters long
      Then the terminal is labelled with the first 128 characters of its id

    @mc
    Scenario: Worktree cleanup leaves a worktree with a running terminal alone
      Given a finished thread's worktree has a running terminal
      When storage cleanup looks for worktrees to remove
      Then that worktree is kept

    # Upstream #18669: terminals open for threads whose ids are very long, such as subagents'.
    @mc
    Scenario: A thread with a very long id gets a terminal
      Given a subagent thread whose id is 200 characters long
      When the user opens a terminal in it
      Then a shell starts in the thread's workspace

    # Upstream #9954: shells did not say which terminal they ran in, or said another one's name.
    @mc @priority-low
    Scenario: A new shell knows it runs in HAL-C2's terminal
      When a terminal opens
      Then the shell sees TERM_PROGRAM "hal-c2" and TERM_PROGRAM_VERSION the MC's version
      But a value the user set for either is kept

    # Upstream #24156: opening a thread's terminal after storage cleanup removed its managed worktree failed with a missing cwd.
    @mc
    Scenario: Opening a terminal recreates a managed worktree removed by storage cleanup
      Given storage cleanup has removed an idle thread's managed worktree
      When a client opens, attaches to, or restarts that thread's terminal
      Then the MC recreates the thread's managed worktree before starting the shell

    # Upstream #24574: legacy terminal history filename lookup could match a hashed "terminal_"
    # filename belonging to another thread, allowing cross-thread history reads or deletes.
    @mc @priority-high
    Scenario: Legacy terminal history lookups cannot collide across threads
      Given two threads store terminal history in the same history directory
      When a terminal lookup or cleanup resolves a legacy history name starting with "terminal_" in any letter case
      Then the legacy lookup rejects that name so one thread can never read or delete another thread's history

    # Upstream #30969: normalizing $SHELL split on the first space, breaking login shell paths
    # that contain a space such as "/Users/Jane Doe/.local/bin/fish".
    @mc
    Scenario: Terminals start a $SHELL whose path contains spaces
      Given the user's "$SHELL" path contains a space such as "/Users/Jane Doe/.local/bin/fish"
      When the MC opens an integrated terminal
      Then it starts that shell path intact while still splitting trailing flags like "/bin/bash -l"

    # Upstream #37069: a dash or an equals sign after a space cut the shell's path short, and the terminal exited.
    @backlog @mc @priority-low
    Scenario Outline: A $SHELL path with a dash or an equals sign after a space is started whole
      Given "$SHELL" is "<path>", which names an installed shell
      When the MC opens an integrated terminal
      Then the shell that runs is "<path>"

      Examples:
        | path                         |
        | /home/Jane -Doe/bash         |
        | /home/Jane -Doe=Smith/bash   |
        | /home/Jane -Doe Smith/bash   |

  Rule: Clients open and hide the terminal without stopping it

    @desktop
    Scenario: The user shows and hides the terminal on desktop
      Given a thread whose environment can run terminals
      When the user shows the terminal
      Then the thread's terminal is visible and has focus
      When the user hides the terminal
      Then the terminal is hidden
      And its shell keeps running

    @desktop
    Scenario: The terminal toggle is only offered where a terminal can run
      Given the selected thread's environment cannot run terminals
      Then the user is not offered a way to show the terminal

    @desktop
    Scenario Outline: The desktop terminal keeps a sensible height
      Given the terminal is showing in a window 1000 pixels tall
      When the user drags the terminal to <requested> pixels tall
      Then the terminal is <height> pixels tall

      Examples:
        | requested | height |
        | 100       | 180    |
        | 400       | 400    |
        | 900       | 750    |

    @desktop
    Scenario: Shrinking the window pulls a tall terminal back within its limit
      Given the terminal is showing 700 pixels tall in a window 1000 pixels tall
      When the user shrinks the window to 600 pixels tall
      Then the terminal is 450 pixels tall
      And the terminal's shell is resized to match

    @desktop
    Scenario: A hidden terminal stops drawing but keeps reading its shell
      Given the terminal is running a build that prints continuously
      When the user hides the terminal
      Then the terminal does no drawing work
      And the shell's output keeps being read and its replies keep being sent
      When the user shows the terminal again
      Then the terminal is drawn in full and shows the latest output

    @desktop
    Scenario: Hiding the terminal does not shrink the shell
      Given the shell is running at 120 columns and 30 rows
      When the user hides the terminal so that it has no size
      Then the shell is not resized
      When the user shows the terminal at the same size again
      Then it is drawn again without a resize

    @desktop
    Scenario: Hiding and showing the terminal keeps what it was showing
      Given the terminal shows the output of a running build
      When the user hides the terminal and shows it again
      Then the same output is still on screen without a reload

    @tui
    Scenario: Opening the terminal in the terminal client starts the thread's default terminal
      Given a thread with no terminal open in the terminal client
      When the user opens the terminal
      Then the thread's default terminal is shown with focus
      And it is attached to the thread's working folder

    @tui
    Scenario: Hiding the terminal in the terminal client keeps its shell running
      Given the terminal is open in the terminal client
      When the user hides the terminal
      Then focus returns to the prompt
      And the shell keeps running on the server

    @desktop
    Scenario: A new terminal opened from the drawer uses the thread's launch context
      Given a thread working in a worktree
      When the user opens another terminal from the drawer
      Then it starts in the same folder and worktree as the thread

    @desktop
    Scenario: A terminal started by a project script shares that script's launch context
      Given a project script is running in a terminal
      When the user opens another terminal next to it
      Then the new terminal starts in the same folder and worktree as the script

    @mobile
    Scenario: The user opens a thread's terminal on the phone
      Given a thread with a running terminal on a paired environment
      When the user opens the thread's terminal on the phone
      Then the phone shows the same terminal and its recent output

    # Upstream #16039: a checkout terminal reopened in the thread's later worktree.
    @backlog-desktop @backlog-mobile @shared
    Scenario: A terminal in the checkout stays there after the thread gets a worktree
      Given a thread's terminal runs in the project's checkout
      And the thread has since moved to a worktree
      When the user opens that terminal again
      Then it opens in the project's checkout

    # Upstream #36647: leaving a narrow mobile terminal with Back kept its cached attach stream
    # alive, preventing a wider desktop viewer from reclaiming the shared PTY column width.
    @backlog-desktop @backlog-mobile @shared
    Scenario: Closing a narrow terminal view releases the shared terminal grid for wider viewers
      Given a desktop client and a narrow mobile client are attached to the same thread terminal
      When the user leaves the mobile terminal view
      Then the mobile attach stream closes and the desktop viewer reclaims its full column width

    # Upstream #29654: closing and reopening a terminal while the first terminal.open was still
    # waiting on a workspace lease reused the same terminal id and let the earlier close event
    # kill the newly opened shell.
    @backlog @desktop
    Scenario: Reopening a terminal while its first open is still pending does not close the new shell
      Given opening a thread terminal is delayed waiting on a workspace lease
      When the user closes the pending terminal and immediately opens a new one
      Then the earlier close event does not close the new terminal viewport or kill its shell

  Rule: Settling a thread closes its idle shells and leaves running commands alone

    # Upstream #13673: closing every terminal on settle killed dev servers, so only shells at an idle prompt close.
    @mc
    Scenario: Settling a thread closes its terminals that wait at an idle prompt
      Given a thread's only terminal is a shell waiting at an idle prompt
      When the user settles the thread
      Then that terminal is closed

    @mc
    Scenario: Settling a thread keeps a terminal that is running a command
      Given a thread has a terminal running "sleep 60"
      When the user settles the thread
      Then that terminal keeps running

    # Upstream #37125: settling closed terminals whose program had replaced the shell or was a script run by another shell, and their work was lost.
    @backlog @mc @priority-high
    Scenario Outline: Settling a thread keeps a terminal whose program does not look like a command
      Given a thread has a terminal where <program>
      When the user settles the thread
      Then that terminal stays open and its program runs on

      Examples:
        | program                                                     |
        | a program started with "exec" took the shell's place        |
        | a Bash script in the foreground waits for the user to type  |
        | the MC cannot tell which program has the foreground         |

    @mc
    Scenario: A closed terminal keeps its output and a reopened one starts a new shell
      Given a settled thread's idle terminal has been closed
      When the user opens that terminal again
      Then the terminal still shows the output from before it closed
      And a new shell starts in the same folder

    @mc
    Scenario: A prompt helper forked from an idle shell is not a running command
      Given a terminal's shell is waiting at an idle prompt and its prompt theme has forked a copy of the shell
      When the terminal's running state is read
      Then the terminal is not running
