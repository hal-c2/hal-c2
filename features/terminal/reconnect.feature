# Sources:
#   https://github.com/pingdotgg/t3code/pull/32047
#   https://github.com/pingdotgg/t3code/pull/37233
#   https://github.com/pingdotgg/t3code/pull/36368
#   https://github.com/pingdotgg/t3code/pull/36355
#   https://github.com/pingdotgg/t3code/pull/25193
#   https://github.com/pingdotgg/t3code/pull/18444
#   https://github.com/pingdotgg/t3code/pull/9221
#   https://github.com/pingdotgg/t3code/pull/17181
#   https://github.com/pingdotgg/t3code/pull/24352
#   docs/user/terminal.md (server-owned sessions, scrollback limits)
#   docs/internals/terminal-runtime.md (bounded restore, query stripping, 512 KiB client buffer)
#   packages/contracts/src/terminal.ts (TerminalAttachInput, TerminalAttachStreamEvent, TerminalMetadataStreamEvent, history limits)
#   apps/server-ex/lib/hal_c2/terminal.ex (attach, restartIfNotRunning, history persistence)
#   apps/server-ex/lib/hal_c2/terminal/history.ex (query stripping, split escapes, UTF-8 carry, trimming)
#   apps/server-ex/lib/hal_c2/terminal/answers.ex (one answer to a program from the clients that share it)
#   apps/server/src/terminal/Manager.ts (evictInactiveSessionsIfNeeded, legacy per-thread log migration, readHistory)
#   apps/server/src/terminal/Manager.test.ts, OutputProtocol.test.ts (attach streams across close and
#     reopen, output during the snapshot, ordering through exit, the pending-output window)
#   apps/server-ex/lib/hal_c2/terminal/hub.ex (metadata snapshot, upsert, remove)
#   apps/server-ex/lib/hal_c2/web/protocol.ex (terminal and terminals subscription shapes, unknown MC)
#   apps/server-ex/lib/hal_c2/web/socket.ex (remote terminal hub watch)
#   apps/server-ex/test/hal_c2/terminal_test.exs
#   apps/tui/src/components/ThreadTerminalDrawer.tsx (snapshot replay, 128 KiB tail)
#   apps/tui/src/connection.ts (subscribeTerminal, subscribeTerminalMetadata)
#   apps/web/src/components/TerminalEventSync.tsx
#   Cross-domain: connections/ owns remote transport; mc/ owns cluster routing.
#   https://github.com/pingdotgg/t3code/pull/21654
#   https://github.com/pingdotgg/t3code/pull/29604
#   https://github.com/pingdotgg/t3code/pull/29649
#   https://github.com/pingdotgg/t3code/pull/29696
#   https://github.com/pingdotgg/t3code/pull/36020
#   https://github.com/pingdotgg/t3code/pull/36024
#   https://github.com/pingdotgg/t3code/pull/36027
#   https://github.com/pingdotgg/t3code/pull/36022
#   https://github.com/pingdotgg/t3code/pull/35537
#   https://github.com/pingdotgg/t3code/pull/33942

Feature: Reattaching to terminals
  A terminal outlives the client that opened it. Any client, on any device, can attach later
  and pick up where the shell is, with its recent history replayed.

  Rule: Attaching replays history and then streams live output

    @mc
    Scenario: Attaching to a running terminal replays its history first
      Given a running terminal that has printed "build ok"
      When a second client attaches to it
      Then the second client first receives a snapshot containing "build ok"
      And then receives new output as it happens

    @mc
    Scenario: Two clients attached to one terminal see the same output
      Given two clients attached to the same terminal
      When one client runs "date"
      Then both clients receive the date

    # Upstream #24352: a desktop and a phone of different sizes resized one shared terminal without
    # telling each other, clipping a full-screen program on one of them.
    @mc @priority-high
    Scenario: A shared terminal is as large as its smallest attached client
      Given a desktop with room for 130 columns and 40 rows is attached to a terminal
      When a phone with room for 50 columns and 15 rows attaches to it
      Then the running program sees 50 columns and 15 rows
      And both clients are told the terminal is 50 columns and 15 rows
      When the phone leaves
      Then the running program sees 130 columns and 40 rows

    # Upstream #24352: each client draws the shared size, clamped to the room it has.
    @backlog-desktop @backlog-mobile @desktop @mobile @tui
    Scenario: A client draws a shared terminal at the size its program sees
      Given a terminal is shared at 50 columns and 15 rows
      When the user opens it on a client with room for more
      Then the client draws 50 columns and 15 rows, with nothing of the program cut off
      And opening the phone's keyboard tells the MC the room the phone has left

    # Upstream #37233: two viewers of one terminal both answered Vim's questions, and the second answer was typed into the file.
    # Every client that shows a terminal answers a program that asks it something, such as
    # where the cursor is, and a second answer reads as typed text.
    @mc
    Scenario: A program that asks its terminal something gets one answer from the clients that share it
      Given a program in a terminal shared by two clients asks where the cursor is
      When both clients answer it
      Then the program gets one answer
      When the client that answered leaves and the program asks again
      Then the other client's answer reaches the program

    @mc
    Scenario: Two pages of one client attached to one terminal each see its output
      Given one client attached twice to the same terminal
      When the terminal prints "for both pages"
      Then both pages receive "for both pages"
      When one page leaves
      And the terminal prints "still here"
      Then the other page receives "still here"

    @mc
    Scenario: Attaching to an unknown terminal with a folder opens it
      Given the thread has no terminal "term-2"
      When a client attaches to "term-2" in "/work/app"
      Then a shell starts in "/work/app"
      And the client receives its snapshot

    @mc
    Scenario: Attaching to a terminal whose shell ended can restart it
      Given a terminal whose shell has exited
      When a client attaches asking to restart it if it is not running
      Then a new shell starts
      And the client is told the terminal restarted

    @mc
    Scenario: Attaching to a terminal whose shell ended shows its last output
      Given a terminal whose shell has exited after printing "done"
      When a client attaches without asking for a restart
      Then the client receives the history containing "done"
      And the terminal is reported as exited

    @mc
    Scenario: Detaching a client leaves the shell running
      Given a client attached to a running terminal
      When the client disconnects
      Then the shell keeps running
      And its output keeps being recorded

    # A terminal on another MC drops a client's socket when the link between the
    # MCs blips; typing still reached the shell, but nothing came back.
    @mc
    Scenario: A terminal lost with its MC is attached again when the MC is back
      Given a client attached to a running terminal
      When the terminal's MC leaves the cluster for a moment
      Then the client is told in the terminal that the connection was lost
      When the terminal's MC is back
      Then the client is asked to attach again
      And attaching again follows the terminal's output

    # Upstream #29696: after the connection dropped and came back, the MC sized the terminal as when
    # it was first opened and the client never sent its size again.
    @mc @desktop @mobile @tui @backlog-desktop @backlog-mobile
    Scenario: A terminal fits its pane again after the client reconnects
      Given a client attached to a running terminal and then made its pane larger
      When the client's connection drops and comes back
      Then the terminal is sized to the pane as it is now
      And not to the size it had when it was first opened

    # Upstream #32047: a size the server failed to take was never sent again while the connection
    # stayed up, so the program kept wrapping at the old width.
    @shared @backlog
    Scenario: A terminal size that failed to reach the program is sent again
      Given a client is attached to a running terminal
      When the user narrows its pane and the MC fails that one resize
      Then the client sends the pane's size as it is now once more
      And the running program sees the narrower size
      But a size that fails twice is not sent over and over

    # Upstream #18444: opening a closed terminal again on purpose still starts a new shell.
    # Legacy: apps/server/src/terminal/Manager.test.ts (keeps attach streams live when a terminal id is
    #   closed and reopened)
    @mc
    Scenario: A client attached to a terminal stays attached when it is closed and opened again
      Given a client attached to a running terminal
      When the terminal is closed and then opened again
      Then the client is told the terminal closed
      And receives a snapshot of the new shell
      And does not have to attach again

    # Upstream #18444: a resumed attach reports a closed terminal as closed instead of reopening it;
    # a terminal the MC lost in a restart is still opened again.
    @mc
    Scenario: Reconnecting does not reopen a terminal the user closed
      Given a client attached to "term-1"
      And the user closed "term-1"
      When the client reconnects and resumes its attach to "term-1"
      Then the client is told "term-1" is closed
      And no shell starts for "term-1"

    # Legacy: apps/server/src/terminal/Manager.test.ts (buffers attach output delivered during the
    #   initial snapshot callback; streams attach snapshots followed by live events without duplicates)
    @mc
    Scenario: Output that arrives while a client is receiving its snapshot is not lost
      Given a running terminal whose shell prints as a client attaches
      When the shell prints "during snapshot" before the client has taken its snapshot
      Then the client receives its snapshot first
      And then receives "during snapshot" exactly once
      And receives no second snapshot

    # Legacy: apps/server/src/terminal/Manager.test.ts (preserves queued PTY output ordering through exit
    #   callbacks)
    @mc
    Scenario: Output queued before a shell ends arrives before its exit
      Given a running terminal
      When the shell prints "first" and "second" and exits at once
      Then attached clients receive "first", then "second", then the exit
      And a client attaching afterwards receives a snapshot that already includes the exit

    # Upstream #33942: attaching to a terminal with a large server history sent megabytes that clients immediately discarded.
    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: Attaching to a terminal replays only up to the client's history limit
      Given a terminal has several megabytes of retained output on the MC
      When a client attaches with a 512 KiB history limit
      Then the MC sends only the trailing history within that byte limit
      And live output continues from where the trimmed snapshot ended

  Rule: The MC keeps a bounded, replayable history

    @mc
    Scenario: History is kept across the terminal closing unless deletion is asked for
      Given a terminal that has printed "migrations applied"
      When a client closes the terminal without deleting its history
      And later opens the same terminal again
      Then the new shell's history begins with "migrations applied"

    # Upstream #9221: replayed history could leave a new shell in a dead app's alternate
    # screen, with a hidden cursor and its keyboard and mouse modes; reopening now resets them.
    @mc
    Scenario: A shell that died inside a full-screen program does not leave its modes behind
      Given a terminal whose shell exited while a full-screen program had hidden the cursor and captured the mouse
      When a client opens the terminal again
      Then the history is shown with the cursor visible
      And keys and the mouse reach the new shell as ordinary input

    # Upstream #9221: a reopened terminal keeps at most the 512 KiB a client replays.
    @mc @priority-low
    Scenario: A reopened terminal keeps only as much history as a client replays
      Given a terminal that printed 2 MiB before its shell exited
      When a client opens the terminal again
      Then the new shell's history holds the newest 512 KiB of that output

    @mc
    Scenario: A terminal whose id is too long for a file name keeps its history
      Given a terminal whose id is 200 characters long that has printed "long id build"
      When a client closes the terminal without deleting its history
      And later opens the long terminal again
      Then its history contains "long id build"

    # Upstream #21654: on an encrypted home whose file names stop at 143 bytes, a delegated
    # thread's long ids made its terminal history unreadable and its worktree setup failed.
    @mc @priority-low
    Scenario: A terminal of a thread with a long id keeps its history where file names are short
      Given the MC's home is on a filesystem that allows file names of at most 143 bytes
      And a delegated thread whose id and terminal id together are 200 characters long
      When the thread's setup terminal starts and prints "installing"
      And a client opens that terminal again
      Then its history contains "installing"

    @mc
    Scenario: Closing a terminal with history deletion removes its saved output
      Given a terminal that has printed "secret token"
      When a client closes the terminal and deletes its history
      Then no saved output remains for that terminal

    @mc
    Scenario: Closing every terminal of a thread at once
      Given a thread with terminals 1, 2 and 3
      When a client closes the thread's terminals without naming one
      Then all three shells stop

    @mc
    Scenario: History is saved to disk once output goes quiet
      Given a terminal that keeps printing output
      When the output stops for half a second
      Then the history is written to the MC's terminal store

    # Upstream #17181: a terminal that never went quiet kept the history writer to itself.
    @mc @priority-low
    Scenario: A busy terminal does not hold up saving another terminal's history
      Given four terminals that never stop printing
      And a fifth terminal whose output has just gone quiet
      When the MC next saves terminal history
      Then the fifth terminal's history is saved after at most one batch of the busy terminals

    @mc
    Scenario Outline: History keeps the newest output within its limits
      Given a terminal that has printed <amount>
      When a client attaches
      Then the replayed history keeps only the newest <kept>

      Examples:
        | amount          | kept             |
        | 6,000 lines     | 5,000 lines      |
        | 10 MiB of text  | 8 MiB of text    |

    @mc
    Scenario: The MC keeps at most 128 ended terminals in memory
      Given the MC holds 128 terminals whose shells have ended
      When another terminal's shell ends
      Then the ended terminal that changed least recently is dropped from the MC's list
      And its saved output stays on disk
      And a terminal whose shell is running is never dropped

    @mc
    Scenario: Output saved by an older layout is picked up by the default terminal
      Given the terminal log folder holds an old per-thread file for "thread-1" with the text "old build"
      When a client opens the default terminal of "thread-1"
      Then the history begins with "old build"
      And the old file is replaced by the default terminal's own saved file
      And the terminal "term-2" of that thread does not receive the old text

    @mc
    Scenario: Replayed history does not make the shell answer old questions
      Given a program asked the terminal for its cursor position and colours
      When a client attaches and the history is replayed
      Then the replay does not contain those questions or their answers
      And the shell receives no stray replies

    @mc
    Scenario: Replayed history keeps what draws the screen
      Given a program changed the cursor shape and saved the cursor
      When a client attaches and the history is replayed
      Then the replay keeps the cursor shape and the saved cursor

    @mc
    Scenario: A character split between two reads is kept whole
      Given the shell prints an emoji whose bytes arrive in two reads
      When a client attaches and the history is replayed
      Then the emoji appears once and intact

    @mc
    Scenario: An escape sequence split between two reads is kept whole
      Given the shell prints a colour change whose bytes arrive in two reads
      When a client attaches and the history is replayed
      Then the colour change is applied and no stray characters appear

    # Upstream #36355: non-ASCII text ending an incomplete CSI survives replay.
    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: Non-ASCII text ending an incomplete CSI survives replay
      Given the terminal prints an unfinished CSI followed by "é build done"
      When the user reconnects to the session
      Then the replay includes "é build done"

    # Upstream #36368: trimmed history starts outside terminal control sequences.
    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: Trimmed history starts outside terminal control sequences
      Given the history limit cuts through a long window title command followed by "OK"
      When the user reconnects to the terminal
      Then the replay shows "OK" without exposing any of the title as output

    # Upstream #25193: a cancelled control sequence swallowed the output after it from saved history.
    @mc
    Scenario Outline: Output after a cancelled control sequence survives the replay
      Given the shell starts <sequence>, cancels it with <cancel> and then prints "build done"
      When a client attaches and the history is replayed
      Then the replay shows "build done"

      Examples:
        | sequence                 | cancel |
        | a colour change          | CAN    |
        | a window title           | SUB    |
        | a device control string  | CAN    |

    # Upstream #29604: an OSC, DCS, PM or APC string with no terminator held back every later
    # output from saved history; the live terminal ends such a string at the next ESC.
    @mc
    Scenario Outline: Output after an unterminated <string> survives the replay
      Given the shell prints <string> with no terminator, then coloured "build done", and exits
      When a client attaches and the history is replayed
      Then the replay shows "build done" in its colour, as the live terminal did

      Examples:
        | string                  |
        | a hyperlink cut short   |
        | a window title          |
        | a device control string |

    # Upstream #29649: text with a character in U+0080 to U+009F, common in double-encoded text, was
    # read as the start of a control string and held back every later output from saved history.
    @mc
    Scenario: Output after text with a C1 character survives the replay
      Given the shell prints a file holding the double-encoded text "â€\u009d" and then "build done"
      When a client attaches and the history is replayed
      Then the replay shows that text and "build done", as the live terminal did


    @mc
    Scenario: Invalid bytes in the output become replacement characters
      Given the shell prints bytes that are not valid UTF-8
      Then attached clients see a replacement character in their place

    # Upstream #36020: saved terminal history treated BEL (0x07) inside a DCS sequence as ending
    # the DCS string early, leaking the trailing payload onto replay.
    @mc @priority-low
    Scenario: A BEL character inside a DCS sequence does not end it early in saved terminal history
      Given terminal output contains a DCS sequence whose payload includes a BEL byte before ST
      When a client reconnects and replays saved terminal history
      Then the entire DCS sequence is stripped or handled intact without leaking its trailing bytes

    # Upstream #36024: saved terminal history kept the obsolete ESC Z (DECID) device identity
    # query, causing terminals to send stray identity replies on reconnect replay.
    @mc @priority-low
    Scenario: Saved terminal history drops ESC Z identity queries before replay
      Given terminal output included an ESC Z (DECID) identity query
      When a client reconnects and replays saved terminal history
      Then the ESC Z query is omitted so the terminal sends no stray identity reply

    # Upstream #36027: CSI query sequences containing embedded C0 control bytes bypassed query
    # stripping in saved history while dropping printable C0 effects when mishandled.
    @mc @priority-low
    Scenario: Saved terminal history strips CSI queries with embedded control bytes while keeping C0 effects
      Given terminal output contains a CSI device query with an embedded C0 control byte such as backspace or newline
      When a client reconnects and replays saved terminal history
      Then the CSI query is stripped without triggering a reply while the embedded C0 control effect is preserved

    # Upstream #36022: saved terminal history treated UTF-8 U+009C (C2 9C) as an 8-bit ST string
    # terminator inside an OSC sequence, terminating the OSC string early.
    @mc @priority-low
    Scenario: A UTF-8 U+009C does not terminate an OSC sequence early in saved terminal history
      Given terminal output contains an OSC sequence carrying UTF-8 U+009C before its real terminator
      When a client reconnects and replays saved terminal history
      Then the OSC sequence stays intact until its actual BEL or ESC backslash terminator

    # Upstream #35537: tertiary Device Attributes (CSI = c / CSI = 0 c) queries were left in replay history and caused terminal emulators to emit replies on attach.
    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: Tertiary device-attribute queries are stripped before terminal history is replayed
      Given a terminal's recorded history contains a tertiary device-attribute query
      When a client attaches to that terminal
      Then the replayed history omits the tertiary device-attribute query
      And the client does not emit an unsolicited device-attribute reply into the shell

  Rule: Clients discover terminals and follow them across reconnects

    @mc
    Scenario: A client watching terminals gets the current list and then changes
      Given the MC runs terminals for two threads
      When a client starts watching the MC's terminals
      Then it first receives both terminals
      And then it is told each time a terminal is added, changes or goes away

    @mc
    Scenario: A closed terminal is removed from the list
      Given a client is watching the MC's terminals
      When another client closes one of the terminals
      Then the watching client is told that terminal was removed

    @mc
    Scenario: A client attaches to a terminal on another MC of the cluster
      Given a cluster of two MCs
      And a thread whose terminal runs on the second MC
      When a client connected to the first MC attaches to that terminal
      Then the client receives the terminal's history and live output from the second MC

    @mc
    Scenario: Attaching to an MC the cluster does not know fails
      When a client attaches to a terminal on an MC the cluster does not know
      Then the subscription fails with "unknown MC"

    @tui
    Scenario: The terminal client replays a bounded tail on attach
      Given a terminal with several megabytes of history
      When the terminal client shows it
      Then the terminal client replays only the newest 128 KiB
      And the terminal shows the latest screen quickly

    @tui
    Scenario: The terminal client restarts an ended shell when it shows the terminal
      Given the thread's terminal shell has exited
      When the user opens that terminal in the terminal client
      Then a new shell starts in the thread's folder

    @desktop
    Scenario: The web terminal keeps up to 512 KiB of output per terminal
      Given a terminal that has printed more than 512 KiB since the client attached
      Then the client keeps the newest 512 KiB

    @mobile
    Scenario: The phone reattaches to a terminal after losing its connection
      Given the phone shows a running terminal
      When the phone loses its connection and reconnects
      Then the terminal shows its history and continues streaming
