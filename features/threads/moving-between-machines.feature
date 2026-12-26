# Sources:
#   apps/server-ex/lib/hal_c2/space/page_agent.ex (what a page says when its agent's thread moves)
#   AGENTS.md (What the fork adds: threads move between machines, including the agent's own session)
#   docs/user/thread-migration.md (copying a thread to another machine by file)
#   docs/user/portable-handoffs.md (the fallback when a native session cannot be carried)
#   apps/server/scripts/thread-transfer.ts (legacy archive: format "hal-c2-thread-export" version 1,
#     thread events, projection rows, attachments and terminal logs as base64 with sha256; target
#     project inferred from the workspace root or the only project, else named)
#   apps/server/scripts/list-threads.ts, export-thread.ts, import-thread.ts (command-line listing, export
#     and import: overwrite and own-install guards, backup, cleanup, file name checks, opt-in scrollback)
#   apps/server-ex/lib/hal_c2/streams.ex, apps/server-ex/lib/hal_c2/stream_state.ex (a thread is one
#     event stream owned by one MC)
#   apps/server-ex/lib/hal_c2/thread_move.ex (the destination asks before it imports, and a move cut
#     off after that is settled by what the destination says, or, removed from the cluster, by what
#     every other member says, a switched-off one once it is back)
#   apps/server-ex/lib/hal_c2/orchestration/delegation.ex (a task's end is told in its caller's stream)
#   apps/server-ex/lib/hal_c2/thread_archive.ex (what the destination writes of a thread: a plugin's
#     mark stays behind)
#   apps/server-ex/lib/hal_c2/portable_sessions.ex (a session the destination already has is its own:
#     an import leaves it as it is, also where OpenCode wrongly says it is not there, and an import that
#     fails takes back only a session it made)
#   apps/server-ex/lib/hal_c2/plugins/package.ex (threadsStay read from the package on disk; an install
#     cut off at any point leaves the package installed or aside, never missing)
#   apps/server-ex/lib/hal_c2/project_environment.ex (a session loads the environment of the project it
#     runs in, on the machine it runs on)
#   apps/server-ex/lib/hal_c2/shell.ex, apps/server-ex/lib/hal_c2/cluster.ex (cluster-wide sidebar keyed
#     by MC, offline members keep their rows)
#   apps/server-ex/lib/hal_c2/checkpoint.ex (checkpoints are hidden commits under
#     refs/hal-c2/orchestration-v2/checkpoints/... in the project's repository)
#   apps/server-ex/lib/hal_c2/attachments.ex (attachments live in the MC's data, served by the
#     MC that owns the thread)
#   apps/server-ex/lib/hal_c2/terminal/history.ex (a terminal's scrollback)
#   apps/server-ex/lib/hal_c2/agent_sessions.ex (a remote URL as host/owner/repo, shared by every clone)
#   apps/server-ex/lib/hal_c2/orchestration/handoff.ex (native session when the provider can, else a
#     trimmed transcript)
#   apps/server-ex/lib/hal_c2/mcp/tools/threads.ex (agent-facing thread tools and their error codes)
#   apps/desktop-qt/src/native/ThreadMenuController.cpp (the menu's and the palette's thread.move,
#     stopping a turn before moving), ShellStore.cpp (located: a key from before a move finds the
#     thread where it lives now), ComposerController.cpp (no sending while a thread is moving)
#   apps/desktop-qt/tests/native/tst_Features.cpp (runs the desktop's scenarios against a fake cluster)
#   apps/tui/src/host/moveState.ts (the menu's and the palette's move, asking its questions in the picker),
#     apps/tui/src/clusterClient.ts (one list over the cluster's machines; a thread's requests follow it)
#   apps/tui/src/host/features/conversation.ts (a link to a thread on a machine out of reach says where)
#   Shared domain: providers/portable-sessions.feature owns how each provider's native session is
#   carried; threads/migration-and-handoffs.feature owns the transcript handoff and its budget;
#   connections/cluster.feature owns forming the cluster and the shared sidebar;
#   mc/orchestration/checkpoints-and-rollback.feature owns capturing checkpoints.
#
# Decisions recorded here:
#   - A move keeps the thread's id. The machine it left keeps only a forwarding record, so links,
#     notifications and forks that name the thread still find it.
#   - The destination owns the thread only once it has confirmed the whole thing; until then the
#     source keeps it, unchanged and read-only. A move that fails leaves the thread where it was.
#   - Terminal scrollback travels as history. Running terminals do not: they belong to the source
#     machine and are closed when the thread leaves, after the user is told.
#   - What a thread carries can be far larger than the thread: its repository's commits, its
#     agent's session. A move sends a list of the files and the destination copies each one from
#     the source's disk to its own, a piece at a time, so neither machine holds one in memory.
#     What a machine writes for a move it writes under its own directories, not the system's
#     temporary one, which is often kept in memory.
#   - A move within a cluster carries only the commits and files the destination's checkout of
#     the repository does not already have: the destination names the commits its branches are
#     at before the source bundles anything. A thread file is read by a machine the source
#     knows nothing about, so it carries everything the thread's commits reach.
#   - A thread file is read as it was written: the files in it go to disk a piece at a time.
#   - How long a move waits on its destination grows with how much the thread carries. A
#     destination that goes offline ends the wait at once.
#   - Moving has no default shortcut. It is rare and deliberate; the menu, the palette and the
#     agent tool are enough.
#   - Export and import copy a thread between machines that are not in one cluster. Exporting
#     leaves the thread on the source; the user decides what to do with it there.
#   - An agent that moves its own thread cannot stop its running turn to do it, so the move waits
#     for the turn to end. Moving another thread needs the same full-access, default-mode caller
#     as other environment-wide changes (mc/orchestration/mcp-server.feature).
#   - Proposed names: palette entry action:move-thread, agent tool hal_c2_thread_move, CLI tasks
#     mix hal_c2.thread.export and mix hal_c2.thread.import, archive extension .hal-c2-thread
#     (format "hal-c2-thread-export" version 2; version 1 is the previous server's).

Feature: Moving a thread and its agent to another machine
  A thread can leave the machine it lives on and continue on another one. Its conversation,
  attachments and checkpoints go with it, and so does the agent's own session when the
  provider can carry it, so the agent picks up where it left off rather than from a summary.

  Background:
    Given a cluster of the machines "laptop" and "desktop"
    And the project "shop" on each machine is a checkout of the same repository
    And the thread "Alpha" lives on "laptop" in "shop"

  Rule: Moving within a cluster

    @shared @backlog-mobile @priority-high
    Scenario: The user moves a thread to another machine
      When the user moves "Alpha" to "desktop"
      Then "Alpha" is listed under "desktop"
      And "Alpha" is no longer listed under "laptop"
      And the user is looking at "Alpha" on "desktop"

    @shared @backlog-mobile
    Scenario: Only machines that can take the thread are offered
      Given the cluster also has the machine "server", which is offline
      When the user chooses where to move "Alpha"
      Then "desktop" is offered
      And "server" is shown as offline and cannot be chosen
      And "laptop" is not offered

    @shared @backlog-mobile
    Scenario: Machines with the same name are told apart
      Given the cluster also has a second machine called "desktop"
      When the user chooses where to move "Alpha"
      Then both machines called "desktop" are offered, each with its environment id

    @backlog @shared @priority-low
    Scenario: Moving is not offered on a machine that is alone
      Given "laptop" is not in a cluster
      When the user opens the menu for "Alpha"
      Then moving to another machine is not offered
      And exporting "Alpha" to a file is offered

    @mc
    Scenario Outline: The destination project is a checkout of the same repository
      Given "desktop" instead has <projects>
      When the user moves "Alpha" to "desktop"
      Then <outcome>

      Examples:
        | projects                                               | outcome                                                     |
        | one project that is a checkout of the same repository  | "Alpha" moves into that project                             |
        | two projects that are checkouts of the same repository | the user is asked which of the two to move "Alpha" into     |
        | no checkout of the repository                          | the user is asked to pick a project or add one on "desktop" |

    @mc
    Scenario: A checkout of the same repository is recognised by its remote
      Given "shop" on "laptop" is at "~/code/shop" with the remote "git@github.com:acme/shop.git"
      And "desktop" has "~/src/shop-app" with the remote "https://github.com/acme/shop"
      When the user moves "Alpha" to "desktop"
      Then "Alpha" moves into the project at "~/src/shop-app"

    @mc
    Scenario: The user can choose a project that is not the same repository
      Given "desktop" instead has no checkout of the repository of "shop"
      When the user moves "Alpha" to "desktop" into the project "scratch"
      Then "Alpha" moves into "scratch"
      And the user is told checkpoints stay behind because "scratch" is a different repository

    @mc
    Scenario: A worktree thread gets its own worktree on the destination
      Given "Alpha" works in its own worktree on the branch "feature/cart"
      When the user moves "Alpha" to "desktop"
      Then "Alpha" works in a new worktree of "shop" on "desktop" on the branch "feature/cart"
      And the branch has the commits it had on "laptop", including ones never pushed
      And the worktree holds the files as they were at the end of the last run of "Alpha"

    @mc
    Scenario: A thread working in the project's own checkout does not touch the destination's files
      Given "Alpha" works directly in the checkout of "shop" with uncommitted changes
      When the user moves "Alpha" to "desktop"
      Then the checkout of "shop" on "desktop" is left as it was
      And the user is told the uncommitted changes stayed on "laptop"

    @mc
    Scenario: The source's worktree is left for the user
      Given "Alpha" works in its own worktree on "laptop"
      When "Alpha" moves to "desktop"
      Then the worktree on "laptop" is still there with its files
      And it no longer belongs to any thread

  Rule: What travels with the thread

    @mc
    Scenario Outline: The thread keeps who it is
      Given "Alpha" has <detail>
      When "Alpha" moves to "desktop"
      Then "Alpha" on "desktop" still has <detail>

      Examples:
        | detail                                             |
        | its id and title                                   |
        | its agent, model, permission and interaction modes |
        | its parent, root thread and the run it forked from |
        | its pin, snooze, archive and settle state          |
        | its linked pull request                            |
        | its unread state                                   |
        | a pending merge-back from one of its forks         |

    # A plugin that keeps its threads where they are (the next rule) is never moved; this is
    # every other plugin's thread, which holds nothing of it once the plugin has stopped.
    @mc
    Scenario: A thread a plugin started arrives as an ordinary thread
      Given "Alpha" was started by the plugin "tracker", which no longer runs on "laptop"
      When "Alpha" moves to "desktop"
      Then "Alpha" on "desktop" is an ordinary thread, in the thread list

    @mc
    Scenario Outline: The thread keeps what happened in it
      Given "Alpha" has <history>
      When "Alpha" moves to "desktop"
      Then "Alpha" on "desktop" shows <history> as it was

      Examples:
        | history                                         |
        | its messages with their times and authors       |
        | its tool activity, plans and answered approvals |
        | its runs and their outcomes                     |
        | its attachments                                 |
        | the scrollback of its terminals                 |
        | its older runs, which it keeps on disk          |

    @mc
    Scenario: Attachments are served by the machine the thread now lives on
      Given "Alpha" has an image attachment
      When "Alpha" moves to "desktop"
      And a client opens the image in "Alpha"
      Then "desktop" serves the image

    @mc
    Scenario: A thread's files go from disk to disk, never whole through memory
      Given "Alpha" has an attachment larger than the machines send at once
      When "Alpha" is being copied to "desktop"
      Then the partial copy on "desktop" holds the attachment as a file
      And once the move finishes the attachment on "desktop" is the same as it was on "laptop"
      And neither machine keeps the copies it made for the move

    @mc
    Scenario: Checkpoints are carried into the destination's repository
      Given "Alpha" has checkpoints for runs 1 to 3
      When "Alpha" moves to "desktop"
      Then the checkpoints of runs 1 to 3 exist in the repository of "shop" on "desktop"
      And the diff of each of those runs is the same as it was on "laptop"

    @mc
    Scenario: A move carries only what the destination's checkout does not have
      Given "Alpha" has checkpoints for runs 1 to 3
      When "Alpha" is being copied to "desktop"
      Then what "desktop" was sent of the checkpoints leaves out the files its checkout already has
      When the copy finishes
      Then the checkpoints of runs 1 to 3 exist in the repository of "shop" on "desktop"
      And the diff of each of those runs is the same as it was on "laptop"

    @mc
    Scenario: A moved thread can be rewound to a run from before the move
      Given "Alpha" had runs 1 to 3 on "laptop" and moved to "desktop"
      When the user rewinds "Alpha" to run 1
      Then the workspace of "Alpha" on "desktop" is as it was after run 1

    @mc
    Scenario: Checkpoints stay behind when the destination is a different repository
      Given "Alpha" has checkpoints for runs 1 to 3
      When "Alpha" moves to "desktop" into a project that is not the same repository
      Then runs 1 to 3 have no diff on "desktop"
      And "Alpha" cannot be rewound to a run from before the move
      And the user was told this before the move began

    @mc
    Scenario: Running terminals stay on the source and are closed
      Given "Alpha" has a terminal running a development server
      When the user moves "Alpha" to "desktop"
      Then the user is told the terminal will be closed and asked to confirm
      And after the move the terminal on "laptop" is closed
      And its scrollback is readable in "Alpha" on "desktop"

    @mc
    Scenario: Forks and subagent threads stay where they are and keep their lineage
      Given "Beta" on "laptop" is a fork of "Alpha"
      When "Alpha" moves to "desktop"
      Then "Beta" stays on "laptop"
      And "Beta" still names "Alpha" as its parent
      And opening the parent of "Beta" opens "Alpha" on "desktop"

  Rule: A page's agent whose thread moves

    # Spaces stay on their MC, so the page ends its ask here rather than say "working" forever.
    # The agent can go on in its thread on the destination, so this is no failure.
    @mc
    Scenario: The page says its agent's thread moved, and the thread forgets the page
      Given the Space "Research" with the page "Roadmap"
      And an agent asked on "Roadmap" whose page was not told its run ended
      When the user moves "agent of Roadmap" to "desktop"
      Then "Roadmap" says its agent stopped because "its thread moved to desktop"
      And "agent of Roadmap" on "desktop" names no page

    @mc
    Scenario: A move that does not happen leaves the page to its thread
      Given the Space "Research" with the page "Roadmap"
      And an agent asked on "Roadmap" whose page was not told its run ended
      And "agent of Roadmap" is moving to "desktop"
      When the move of "agent of Roadmap" is given up
      Then "Roadmap" says its agent finished without changing the page

  Rule: The agent continues on the destination

    @mc
    Scenario: The agent's own session moves with the thread
      Given "Alpha" runs on an agent whose provider can carry its session
      When "Alpha" moves to "desktop"
      And the user sends a message in "Alpha"
      Then the agent on "desktop" continues its own session from "laptop"
      And it receives no transcript of the earlier conversation

    # Codex compresses the file of a session it has not used for a while, and such a session
    # was left behind (#4194). It moves unpacked: every Codex reads that.
    @mc
    Scenario: A session Codex has compressed moves with the thread
      Given "Alpha" runs on an agent whose provider can carry its session
      And Codex on "laptop" has compressed the session of "Alpha"
      When "Alpha" moves to "desktop"
      And the user sends a message in "Alpha"
      Then the agent on "desktop" continues its own session from "laptop"
      And it receives no transcript of the earlier conversation

    @mc
    Scenario: A compressed session that is cut short stays behind, saying so
      Given "Alpha" runs on an agent whose provider can carry its session
      And Codex on "laptop" has compressed the session of "Alpha"
      And the compressed session of "Alpha" is cut short
      When "Alpha" moves to "desktop"
      And the user sends a message in "Alpha"
      Then the user is told Codex's session on "laptop" could not be read
      And a new agent session starts with the trimmed account of the conversation

    # Its first file alone would bring back the turns the user took out.
    @mc
    Scenario: A session Codex split over several files when it was rewound stays behind, saying so
      Given "Alpha" runs on an agent whose provider can carry its session
      And Codex on "laptop" has rewound the session of "Alpha" into a second file
      When "Alpha" moves to "desktop"
      And the user sends a message in "Alpha"
      Then the user is told Codex's session was rewound on "laptop"
      And a new agent session starts with the trimmed account of the conversation

    @mc
    Scenario: An agent whose session cannot be carried gets the conversation handed over
      Given "Alpha" runs on an agent whose provider cannot carry its session
      When "Alpha" moves to "desktop"
      And the user sends a message in "Alpha"
      Then a new agent session starts on "desktop"
      And the agent receives the trimmed account of the conversation that a handoff gives

    @shared @backlog-mobile
    Scenario Outline: The user is told how the agent continues
      Given "Alpha" runs on an agent whose provider <can> carry its session
      When the user moves "Alpha" to "desktop"
      Then the user is told "<message>"

      Examples:
        | can    | message                                                                         |
        | can    | Alpha moved to desktop. The agent continues its own session there.              |
        | cannot | Alpha moved to desktop. The agent there will get a summary of the conversation. |

    @mc
    Scenario: A carried session that fails to resume falls back to the handoff
      Given "Alpha" moved to "desktop" with its agent's session
      And the agent on "desktop" cannot open the carried session
      When the user sends a message in "Alpha"
      Then a new agent session starts with the trimmed account of the conversation
      And the user is told the agent could not continue its own session

    @mc
    Scenario: The agent is told where the project now lives
      Given "shop" is at "~/code/shop" on "laptop" and at "~/src/shop-app" on "desktop"
      And "Alpha" moved to "desktop"
      When the user sends the first message in "Alpha" since the move
      Then the agent is told the project moved from "~/code/shop" to "~/src/shop-app"

    # A project's environment setting is its machine's (settings/project-environment.feature):
    # the destination loads its own project's, from its own checkout.
    @mc
    Scenario: A moved thread's agent gets the destination project's environment
      Given "shop" on "desktop" loads its environment from its checkout's ".env"
      And "Alpha" moved to "desktop"
      When the user sends the first message in "Alpha" since the move
      Then the agent on "desktop" has the variables of the "desktop" checkout's ".env"

    @desktop
    Scenario: A fork and its source stay related across machines
      Given "Beta" on "laptop" is a fork of "Alpha"
      And "Alpha" has since moved to "desktop"
      When the user looks at the relatives of "Beta"
      Then its parent is "Alpha" on "desktop"
      When the user opens "Alpha" where it lives now
      Then "Beta" is listed as its fork

  Rule: Moving back

    @shared @backlog-mobile @priority-high
    Scenario: A moved thread can be moved back
      Given "Alpha" was moved from "laptop" to "desktop"
      And the user worked in "Alpha" on "desktop"
      When the user moves "Alpha" to "laptop"
      Then "Alpha" is listed under "laptop" with the work done on "desktop"
      And the agent on "laptop" continues the session as it was on "desktop"

    @mc
    Scenario: Moving back does not bring back an old copy
      Given "Alpha" went from "laptop" to "desktop" and back to "laptop"
      When the user opens "Alpha" on "laptop"
      Then it shows the runs made on "desktop"
      And none of its runs appear twice

  Rule: Finding a thread that moved

    @shared @backlog-mobile
    Scenario: A link to a moved thread opens it where it lives now
      Given the user copied a link to "Alpha" while it lived on "laptop"
      And "Alpha" has since moved to "desktop"
      When the user follows the link
      Then "Alpha" opens on "desktop"

    # The machine it left keeps where it went, so a link to it can say where it is even while
    # this client has no list from the machine it lives on now.
    @shared @backlog-desktop @backlog-mobile
    Scenario: A link to a thread on a machine the client cannot reach says where it is
      Given the user copied a link to "Alpha" while it lived on "laptop"
      And "Alpha" has since moved to "desktop", which this client cannot reach
      When the user follows the link
      Then the user is told the thread is on "desktop", which cannot be reached from here
      And the thread the link was followed from stays open

    # A machine that is connected but has sent no list yet will list the thread in a moment.
    @shared @backlog-desktop @backlog-mobile
    Scenario: A link to a thread on a machine still loading its list says to try again
      Given the user copied a link to "Alpha" while it lived on "laptop"
      And "Alpha" has since moved to "desktop", which is still loading its list
      When the user follows the link
      Then the user is told "desktop" is still loading and to try again in a moment
      And the thread the link was followed from stays open

    @shared @backlog-mobile @priority-low
    Scenario: A notification from before the move opens the thread where it lives now
      Given the user was notified that "Alpha" finished while it lived on "laptop"
      And "Alpha" has since moved to "desktop"
      When the user opens the notification
      Then "Alpha" opens on "desktop"

    @mc
    Scenario: A link to a moved thread works while the machine it left is offline
      Given "Alpha" moved from "laptop" to "desktop"
      And "laptop" is asleep
      When a client asks for "Alpha" by its id
      Then it is served by "desktop"

    @mc
    Scenario: A thread is found on its destination as soon as the destination holds it
      Given "desktop" has confirmed it holds "Alpha"
      When a link to "Alpha" is followed before "laptop" has let go
      Then the thread is found on "desktop"

    @mc
    Scenario: A thread that moved and was then deleted is reported as deleted
      Given "Alpha" moved to "desktop" and was deleted there
      When the user follows an old link to "Alpha"
      Then the user is told the thread was deleted

  Rule: Other clients see the move

    @shared @backlog-mobile
    Scenario: Another client sees the thread move
      Given a phone and the desktop app both follow the cluster's threads
      When the user moves "Alpha" to "desktop" from the desktop app
      Then the phone lists "Alpha" under "desktop" and no longer under "laptop"
      And the phone did not have to reconnect

    @shared @backlog-mobile
    Scenario: A client looking at the thread follows it to its new machine
      Given the phone is showing "Alpha"
      When "Alpha" is moved to "desktop" from another client
      Then the phone keeps showing "Alpha"
      And a message sent from the phone reaches "Alpha" on "desktop"

    @shared @backlog-mobile
    Scenario: A client sees that a thread is moving
      Given the phone lists "Alpha"
      When "Alpha" starts moving to "desktop"
      Then the phone shows "Alpha" as moving to "desktop" until it arrives

  Rule: A move that cannot happen changes nothing

    @mc
    Scenario: A thread with a turn running is not moved
      Given the agent is working in "Alpha"
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha is running. Stop it or wait for it to finish before moving it."
      And "Alpha" stays on "laptop" and keeps running

    @mc
    Scenario: A thread waiting for an answer is not moved
      Given the agent in "Alpha" is waiting for the user to approve a command
      When the user moves "Alpha" to "desktop"
      Then the user is told to answer or stop "Alpha" before moving it
      And "Alpha" stays on "laptop"

    # A task's end is told in the thread that delegated it, by the machine both are on: a
    # thread that left before that would wait for the result for ever (hal-c2/hal-c2#3758). The
    # Stop of "stop it and move" stops the tasks too, so that step still moves the thread.
    @mc
    Scenario: A thread that waits for a task it delegated is not moved
      Given the agent of "Alpha" delegated the task "Look" and ended its turn
      When the user moves "Alpha" to "desktop"
      Then the user is told that "Alpha" waits for the task "Look", to stop it or wait for it
      And "Alpha" stays on "laptop" as it was
      And "Alpha" is told the result of "Look" on "laptop" once the task ends

    @mc
    Scenario: A thread that has not heard the result of a task it delegated is not moved
      Given the task "Look" that "Alpha" delegated ended, and its result has not reached "Alpha" yet
      When the user moves "Alpha" to "desktop"
      Then the user is told that "Alpha" has not heard the result of "Look" yet, to move it afterwards
      And "Alpha" stays on "laptop" as it was
      And "Alpha" is told the result of "Look" on "laptop"

    # A follow-up to a finished subagent ends in the thread that delegated to it, as its task
    # did: on another machine nobody would wake that thread (hal-c2/hal-c2#3160). The other
    # thread may move, and the subagent after it.
    @mc
    Scenario: A subagent is not moved away from the thread it works for
      Given the agent of "Alpha" delegated the task "Look", which ended
      When the user moves "Look" to "desktop"
      Then the user is told that "Look" works for "Alpha", to move "Alpha" first
      And "Look" stays on "laptop"
      And "Alpha" is told the result of a follow-up it sends "Look" on "laptop"

    @shared @backlog-mobile @priority-high
    Scenario: The user can stop the turn and move the thread in one step
      Given the agent is working in "Alpha"
      When the user moves "Alpha" to "desktop" and chooses to stop it first
      Then the running turn of "Alpha" is interrupted
      And "Alpha" moves to "desktop"

    # The MC refuses a thread whose turn is starting as it does a running one.
    @tui
    Scenario: A thread whose turn is still starting is stopped and moved the same way
      Given the agent in "Alpha" is still starting
      When the user moves "Alpha" to "desktop" and chooses to stop it first
      Then the running turn of "Alpha" is interrupted
      And "Alpha" moves to "desktop"

    @shared @backlog-mobile @priority-high
    Scenario: A message cannot be sent while the thread is moving
      Given "Alpha" is moving to "desktop"
      When the user writes a message in "Alpha"
      Then the message is kept as a draft
      And it can be sent once "Alpha" has arrived on "desktop"

    # A plugin declares that its threads stay when it launches them
    # (apps/server-ex/lib/hal_c2/plugins/host.ex launch_thread, `stays: true`), and "code-review"
    # does: its sandbox, credential and checkout of untrusted code do not travel, so a review
    # thread that arrived elsewhere would run without them. The refusal comes before anything is
    # read or copied, and it is the MC's own message, which desktop and the TUI show as they
    # show a thread that is running (the phone has no move yet). A fork of such a thread
    # carries the mark, so it is kept on the machine too; forking never leaves the machine.
    @mc
    Scenario: A thread its plugin keeps on the machine is not moved
      Given "Alpha" was started by the plugin "code-review", which keeps its threads on the machine
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      And "Alpha" stays on "laptop" as it was
      And nothing of "Alpha" is left on "desktop"

    # A thread run in a review sandbox (apps/server-ex/lib/hal_c2/open_shell/review.ex) is kept
    # whatever its plugin's manifest says: the sandbox is this machine's.
    @mc
    Scenario: A thread run in a review sandbox is not moved
      Given "Alpha" runs in a review sandbox the plugin "notes" opened on the machine
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha was started by notes, which keeps it on this machine."
      And "Alpha" stays on "laptop" as it was
      And nothing of "Alpha" is left on "desktop"

    @mc
    Scenario: A thread its plugin keeps on the machine is refused while it is idle or running
      Given "Alpha" was started by the plugin "code-review", which keeps its threads on the machine
      And the agent is working in "Alpha"
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      And "Alpha" stays on "laptop" and keeps running

    @mc
    Scenario: A thread its plugin keeps on the machine is offered no destination
      Given "Alpha" was started by the plugin "code-review", which keeps its threads on the machine
      When the user asks which machines "Alpha" could move to
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."

    # A running turn is stopped only once the MC has said the thread may go: the desktop palette
    # lists the cluster's machines without asking it, so choosing one asks before it offers to
    # stop the turn (apps/desktop-qt/src/native/ThreadMenuController.cpp startMove), and the
    # TUI's picker asks before it lists anything.
    @shared @backlog-mobile
    Scenario: A running thread its plugin keeps is not stopped to be moved
      Given "Alpha" was started by the plugin "code-review", which keeps its threads on the machine
      And the agent is working in "Alpha"
      And the user is looking at "Alpha"
      When the user moves the thread to "desktop" from the command palette
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      And the running turn of "Alpha" is not interrupted

    @mc
    Scenario: A thread its plugin keeps on the machine is not exported either
      Given "Alpha" was started by the plugin "code-review", which keeps its threads on the machine
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      And no file is written

    @mc
    Scenario: A fork of a thread its plugin keeps is kept too
      Given "Alpha" was started by the plugin "code-review", which keeps its threads on the machine
      And "Beta" on "laptop" is a fork of "Alpha"
      When the user moves "Beta" to "desktop"
      Then the user is told "Alpha fork was started by code-review, which keeps it on this machine."

    # A review thread and its fork from before the manifest said so carry a plugin mark without
    # "stays". The installed plugin's manifest (`"threadsStay"`) keeps them anyway, whether or not
    # the plugin runs and without an MC having started since the upgrade, so none of them can be
    # moved or exported to land as an ordinary thread in a checkout of untrusted code.
    @mc
    Scenario: A thread started before its plugin kept its threads is kept once the plugin does, even turned off
      Given "Alpha" was started by the plugin "code-review" before it kept its threads on the machine
      And "Beta" on "laptop" is a fork of "Alpha"
      And the plugin "code-review" is installed on "laptop" and keeps its threads there, but is turned off
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      When the user moves "Beta" to "desktop"
      Then the user is told "Alpha fork was started by code-review, which keeps it on this machine."
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      And no file is written

    # Installing a new version moves the old one aside before putting the new one in its place
    # (`mix hal_c2.plugins.install`). The manifest set aside still speaks for the plugin in
    # between, to the MC and to an export run on its own.
    @mc
    Scenario: A thread its plugin keeps is kept while a new version of the plugin is put in place
      Given "Alpha" was started by the plugin "code-review" before it kept its threads on the machine
      And the plugin "code-review" is installed on "laptop" and keeps its threads there, but is turned off
      And a new version of "code-review" is being installed on "laptop", the old one moved aside and the new one not yet in place
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      And no file is written
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."

    # An install cut off between its two renames leaves the old version aside and nothing in its
    # place. The next install puts it back before it copies the new one, so when that one is cut
    # off too (a crash, a full disk), the plugin is still installed and still keeps its threads.
    @mc
    Scenario: A thread its plugin keeps is kept when installs of a new version are cut off
      Given "Alpha" was started by the plugin "code-review" before it kept its threads on the machine
      And the plugin "code-review" is installed on "laptop" and keeps its threads there, but is turned off
      And an install of a new version of "code-review" on "laptop" was cut off between its renames, and the next one while it copied
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      And no file is written
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."

    # The MC starts (or its plugin host does) while the installed plugin's manifest cannot be
    # parsed, so no version of the plugin loads and nothing says whether it keeps its threads. A
    # package that is there but unreadable is taken to keep them: a review thread from before the
    # mark, and its fork, are not let go until the manifest is fixed or the package is removed.
    @mc
    Scenario: A thread its plugin keeps is kept while the plugin's manifest cannot be read
      Given "Alpha" was started by the plugin "code-review" before it kept its threads on the machine
      And "Beta" on "laptop" is a fork of "Alpha"
      And the plugin "code-review" is installed on "laptop" with a manifest that is not valid JSON, so the plugin host loaded no version of it
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      When the user moves "Beta" to "desktop"
      Then the user is told "Alpha fork was started by code-review, which keeps it on this machine."
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then the user is told "Alpha was started by code-review, which keeps it on this machine."
      And no file is written
      When the plugin "code-review" is uninstalled from "laptop"
      Then "Alpha" moves to "desktop"

    # The machine a thread leaves may not keep it: an MC from before plugins kept their threads,
    # or one whose version of the plugin does not say so. The machine it reaches then refuses it,
    # by the thread's mark or by its own copy of the plugin, and the thread stays where it was.
    @mc
    Scenario: A thread its plugin keeps is refused by the machine it would arrive on
      Given "Alpha" was started by the plugin "code-review" before it kept its threads on the machine
      And the plugin "code-review" is installed on "desktop" and keeps its threads there, but is turned off
      When the user moves "Alpha" to "desktop"
      Then the user is told "Alpha was started by code-review, which keeps it on the machine it started on. Alpha was not imported."
      And "Alpha" stays on "laptop" as it was
      And nothing of "Alpha" is left on "desktop"

    @mc
    Scenario Outline: A move the destination cannot take is refused before anything is copied
      Given <situation>
      When the user moves "Alpha" to "desktop"
      Then the user is told "<message>"
      And "Alpha" stays on "laptop" as it was
      And nothing of "Alpha" is left on "desktop"

      Examples:
        | situation                                                | message                                                                   |
        | "desktop" is offline                                     | desktop is offline. Alpha was not moved.                                  |
        | "desktop" does not have the agent "Alpha" runs on        | desktop does not have Claude. Alpha was not moved.                        |
        | the agent "Alpha" runs on is not signed in on "desktop"  | Claude is not signed in on desktop. Sign in there, then move Alpha again. |
        | the directory of the chosen project on "desktop" is gone | The project folder on desktop no longer exists. Alpha was not moved.      |
        | "desktop" has too little free disk space for "Alpha"     | desktop does not have enough free space for Alpha. Alpha was not moved.   |

    # A label is the user's own name for a machine, so two may share one: clients name the
    # destination by its environment id, and a label two machines share is not guessed at.
    @mc
    Scenario: A move to a name two machines share is refused
      Given "desktop" is also called "laptop"
      When the user moves "Alpha" to "laptop"
      Then the user is told several machines are called "laptop" and to name one by its environment id
      And "Alpha" stays on "laptop" as it was

    @backlog @shared
    Scenario: A thread whose agent is missing on the destination can move onto another agent
      Given "desktop" does not have the agent "Alpha" runs on
      When the user moves "Alpha" to "desktop" and picks Codex there
      Then "Alpha" moves to "desktop" on Codex
      And the next message hands the conversation over to Codex

    @mc
    Scenario: A move that breaks off part way leaves the thread on the source
      Given "Alpha" is being copied to "desktop"
      When "desktop" goes offline before it has confirmed the thread
      Then "Alpha" stays on "laptop" and can be used again
      And the user is told the move did not finish and can be tried again

    @mc
    Scenario: A destination that comes back after a broken-off move discards its partial copy
      Given a move of "Alpha" to "desktop" broke off part way
      When "desktop" comes back online
      Then "desktop" does not list "Alpha"
      And the space used by the partial copy is freed

    @mc
    Scenario: A destination that was cut off while copying does not take the thread afterwards
      Given "Alpha" is being copied to "desktop"
      When "laptop" restarts while "desktop" is still copying
      And "desktop" finishes copying
      Then "Alpha" stays on "laptop" and can be used again
      And "desktop" does not list "Alpha"
      And the space used by the partial copy is freed

    @mc
    Scenario: A move cut off while the destination takes the thread waits for the destination
      Given "desktop" is taking "Alpha"
      When "desktop" goes offline before it has confirmed the thread
      Then "Alpha" is still moving to "desktop"
      And the user is told the move was cut off while "desktop" was taking the thread
      When "desktop" comes back without "Alpha"
      Then "Alpha" stays on "laptop" and can be used again

    @mc
    Scenario: The source restarting while the destination takes the thread does not undo the move
      Given "desktop" is taking "Alpha"
      When "laptop" restarts before "desktop" has finished
      And "desktop" finishes taking "Alpha"
      Then "Alpha" lives on "desktop"
      And when "laptop" comes back it lists "Alpha" only under "desktop"

    @mc
    Scenario: A move to a machine that is removed from the cluster is called off
      Given a move of "Alpha" was cut off while "desktop" was taking it
      And "desktop" has not come back
      When "desktop" is removed from the cluster
      Then "Alpha" stays on "laptop" and can be used again

    @mc
    Scenario: A move to a removed machine that passed the thread on is not called off
      Given the cluster also has the machine "server"
      And a move of "Alpha" was cut off after "desktop" took it
      And "desktop" moved "Alpha" on to "server"
      And "desktop" has not come back
      When "desktop" is removed from the cluster
      Then "Alpha" lives on "server"
      And "laptop" keeps only a forwarding record of "Alpha" that names "server"

    @mc
    Scenario: A move to a removed machine waits for a member that is switched off
      Given the cluster also has the machine "server"
      And a move of "Alpha" was cut off after "desktop" took it
      And "desktop" moved "Alpha" on to "server"
      And "desktop" has not come back
      And "server" is switched off
      When "desktop" is removed from the cluster
      Then "Alpha" is still moving to "desktop"
      When "server" is switched back on
      Then "Alpha" lives on "server"
      And "laptop" keeps only a forwarding record of "Alpha" that names "server"

    @mc
    Scenario: The source going offline after the destination confirmed does not undo the move
      Given "desktop" has confirmed it holds "Alpha"
      When "laptop" goes offline before it has let go of "Alpha"
      Then "Alpha" lives on "desktop"
      And when "laptop" comes back it lists "Alpha" only under "desktop"

    @mc
    Scenario: A thread cannot be moved twice at once
      Given the cluster also has the machine "server"
      And "Alpha" is moving to "desktop"
      When another client moves "Alpha" to "server"
      Then the second move is refused because "Alpha" is already moving

    # The destination takes the thread as the move found it, so a change made meanwhile
    # would be lost. Read-only covers the thread's own fields, not only its messages.
    @mc
    Scenario: A thread cannot be renamed while it is moving
      Given "Alpha" is moving to "desktop"
      When another client renames "Alpha" to "Beta"
      Then the rename is refused because "Alpha" is moving to "desktop"
      And "Alpha" lives on "desktop"

  Rule: Moving threads from the list

    @shared @backlog-mobile
    Scenario: Moving from the thread's menu
      When the user opens the menu for "Alpha"
      Then moving to another machine is offered

    @shared @backlog-mobile
    Scenario: Moving from the command palette
      Given the user is looking at "Alpha"
      When the user asks the command palette to move the thread to another machine
      Then the user is asked which machine to move "Alpha" to

    @backlog @desktop @priority-low
    Scenario: Moving several selected threads
      Given "Alpha" and "Beta" on "laptop" are selected
      When the user moves the selection to "desktop"
      Then "Alpha" and "Beta" each move to "desktop"
      And a thread that cannot move stays on "laptop" and is named with its reason

  Rule: Agents can move threads

    @mc
    Scenario: An agent moves another thread
      Given the thread "caller" runs in full-access mode
      And "Alpha" is idle
      When the agent of "caller" moves "Alpha" to "desktop"
      Then "Alpha" moves to "desktop"
      And the agent receives where "Alpha" now lives and whether its session was carried

    @mc
    Scenario: An agent starts and follows a turn on a thread it moved
      Given the thread "caller" runs in full-access mode
      And the agent of "caller" moves "Alpha" to "desktop"
      When the agent of "caller" sends "say done" to "Alpha"
      Then the turn runs on "desktop"
      And the agent of "caller" waits for the turn and reads "done" in "Alpha"

    @mc
    Scenario: An agent's wait on a thread it moved keeps its provider's limit
      Given the thread "caller" runs in full-access mode
      And the agent of "caller" runs on a Claude instance "desktop" does not have
      And "desktop" cuts the waits of agents it does not know to 1 second
      And the agent of "caller" moves "Alpha" to "desktop"
      And the agent of "caller" sends "wait for me" to "Alpha"
      And the turn is running on "desktop"
      When the agent of "caller" waits 3 seconds on "Alpha"
      Then it waits the 3 seconds and is told the turn is still running

    @mc
    Scenario: An agent cannot start a turn a thread it moved no longer allows it
      Given the thread "caller" runs in full-access mode
      And "Alpha" is in plan mode
      And the agent of "caller" moves "Alpha" to "desktop"
      And "Alpha" leaves plan mode on "desktop"
      And "planner" runs in plan mode
      When the agent of "planner" sends "say done" to "Alpha"
      Then the agent of "planner" is refused with "interaction_mode_escalation_denied"
      And no turn runs on "desktop"

    @mc
    Scenario: An agent interrupts a turn on a thread it moved
      Given the thread "caller" runs in full-access mode
      And the agent of "caller" moves "Alpha" to "desktop"
      And the agent of "caller" sends "wait for me" to "Alpha"
      And the turn is running on "desktop"
      When the agent of "caller" interrupts "Alpha"
      Then the turn on "desktop" is interrupted

    @mc
    Scenario: An agent moving its own thread moves once its turn ends
      Given the agent is working in "Alpha"
      When the agent of "Alpha" moves its own thread to "desktop"
      Then the agent is told the move will happen when its turn ends
      And when the turn ends "Alpha" moves to "desktop"

    @mc
    Scenario: An agent's own move that crashes is told in the thread
      Given the agent is working in "Alpha"
      And the agent of "Alpha" moves its own thread to "desktop"
      When the turn ends and the move crashes
      Then "Alpha" stays on "laptop"
      And "Alpha" says that its move to "desktop" did not finish and that it can be moved again
      And "Alpha" shows nothing of what crashed

    @mc
    Scenario: An agent can list the machines a thread can move to
      When the agent of "Alpha" asks where "Alpha" can move
      Then it receives each machine with whether it is online and which of its projects can take "Alpha"

    @mc
    Scenario Outline: An agent's move that cannot be made
      Given <situation>
      When the agent of "caller" moves "Alpha" to <machine>
      Then it fails with code "<code>"

      Examples:
        | situation                          | machine   | code               |
        | "Alpha" has a turn running         | "desktop" | thread_not_movable |
        | "desktop" is offline               | "desktop" | mc_unavailable     |
        | the cluster has no machine "attic" | "attic"   | invalid_request    |
        | "caller" runs in plan mode         | "desktop" | capability_denied  |

  Rule: Moving between machines outside a cluster

    @mc
    Scenario: Exporting a thread from the command line
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread" asking for terminal scrollback
      Then the file holds the thread with its history, attachments, terminal scrollback, checkpoints and the agent's session
      And "Alpha" stays on "laptop" unchanged

    @mc
    Scenario: Importing a thread from the command line into a chosen project
      Given "desktop" has left the cluster
      And the file "alpha.hal-c2-thread" was exported from "laptop"
      When the user imports the file on "desktop" into the project "shop"
      Then "Alpha" is listed under "desktop" in "shop" with everything a move carries

    @mc
    Scenario: A thread file's files are read onto disk a piece at a time
      Given "Alpha" has an attachment larger than the machines send at once
      And the file "alpha.hal-c2-thread" was exported from "laptop"
      When the user imports the file on "desktop" into the project "shop"
      Then the attachment on "desktop" is the same as it was on "laptop"
      And "desktop" keeps none of the copies it made to read the file

    @mc
    Scenario Outline: Importing without naming a project
      Given "desktop" instead has <projects>
      When the user imports "alpha.hal-c2-thread" on "desktop" without naming a project
      Then <outcome>

      Examples:
        | projects                                               | outcome                                                   |
        | one project that is a checkout of the same repository  | "Alpha" is imported into that project                     |
        | two projects that are checkouts of the same repository | the import is refused and asks the user to name one       |
        | no checkout of the repository                          | the import is refused and asks the user to name a project |

    @mc
    Scenario: Importing the same file twice finds the thread already there
      Given "alpha.hal-c2-thread" was imported on "desktop"
      When the user imports it on "desktop" again
      Then the user is told "Alpha" is already on "desktop"
      And there is still one "Alpha"

    @mc
    Scenario: A file from a newer HAL-C2 is refused
      Given "alpha.hal-c2-thread" was exported by a newer HAL-C2 in a format "desktop" does not know
      When the user imports it on "desktop"
      Then the user is told the file needs a newer HAL-C2
      And nothing is imported

    @mc
    Scenario: A file exported by the previous server is imported without the agent's session
      Given a thread file exported by the previous server
      When the user imports it on "desktop"
      Then the thread is listed with its history, attachments and terminal scrollback
      And its next message hands the conversation over to the agent

    # The previous server's format carries the thread as events, and one of them can name the
    # plugin that started it: the destination reads what the events make of the thread, so the
    # file's format lets no thread its plugin keeps in.
    @mc
    Scenario: A file exported by the previous server is refused for a thread its plugin keeps
      Given a thread file exported by the previous server of a thread the plugin "code-review" started
      And the plugin "code-review" is installed on "desktop" and keeps its threads there, but is turned off
      When the user imports it on "desktop"
      Then the user is told "code-review" keeps "Legacy" on the machine it started on
      And nothing is imported

    @mc
    Scenario: A damaged file is refused
      Given one of the attachments in "alpha.hal-c2-thread" does not match its checksum
      When the user imports it on "desktop"
      Then the user is told the file is damaged
      And nothing is imported

    @mc
    Scenario: The threads available for export are listed from the command line
      Given "laptop" holds threads "Alpha" and "Beta" in different projects and a deleted thread "Gamma"
      When the user lists the threads of "laptop" from the command line
      Then each of "Alpha" and "Beta" is listed with its id, its project folder and its title
      And the most recently updated thread is listed first
      But "Gamma" is not listed

    @mc
    Scenario: Listing threads from the command line works while the MC is stopped
      Given the MC on "laptop" is stopped
      When the user lists the threads of "laptop" from the command line
      Then the threads are listed from what "laptop" has stored
      And nothing on "laptop" is changed

    @mc
    Scenario: A machine with no threads says so
      Given "laptop" holds no threads
      When the user lists the threads of "laptop" from the command line
      Then the user is told no threads were found

    @mc
    Scenario: The thread list can be printed as JSON
      When the user lists the threads of "laptop" from the command line asking for JSON
      Then the complete list is printed as one JSON document with each thread's id, title and project

    @mc
    Scenario: A title with line breaks stays on one line in the printed thread list
      Given a thread's title contains line breaks and tabs
      When the user lists the threads of "laptop" from the command line
      Then the thread is printed on one line with the breaks shown as spaces

    @mc
    Scenario: Exporting a thread that does not exist says so
      When the user exports "Zeta" on "laptop" to the file "zeta.hal-c2-thread"
      Then the user is told there is no thread "Zeta" on "laptop"
      And no file is written

    @mc
    Scenario: A thread title that two threads share is not guessed
      Given "laptop" has two threads called "Alpha"
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then the user is told several threads are called "Alpha" and to name one by its id
      And no file is written

    @mc
    Scenario: Exporting never overwrites a file that already exists
      Given the file "alpha.hal-c2-thread" already exists
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then the user is told the output file already exists
      And the existing file is untouched

    @mc
    Scenario: Terminal scrollback leaves with an export only when the user asks for it
      Given "Alpha" has terminal scrollback that may contain secrets
      When the user exports "Alpha" on "laptop" without asking for terminal scrollback
      Then the file holds no terminal scrollback
      When the user exports "Alpha" again asking for terminal scrollback
      Then the file holds the terminal scrollback

    @mc
    Scenario: An exported thread file is readable only by its owner
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then no other user of "laptop" can read the file

    @mc @priority-low
    Scenario: The user is told what an export contained
      When the user exports "Alpha" on "laptop" to the file "alpha.hal-c2-thread"
      Then the user is told the thread's title and id, the file's path, and how many events, attachments and terminal logs it holds

    @mc
    Scenario Outline: A file that is not a thread file is refused
      Given <file>
      When the user imports it on "desktop"
      Then the user is told the file could not be used
      And nothing is imported

      Examples:
        | file                                           |
        | a path where there is no file                  |
        | a file that is not a HAL-C2 thread file        |
        | a thread file cut short                        |

    @mc
    Scenario: Importing into a project the destination does not have is refused
      When the user imports "alpha.hal-c2-thread" on "desktop" into the project "nonexistent"
      Then the user is told "desktop" has no project "nonexistent"
      And nothing is imported

    @mc
    Scenario Outline: A file naming something that does not belong to its thread is refused
      Given a thread file whose <entry> is <problem>
      When the user imports it on "desktop"
      Then the user is told the file is not safe to import
      And nothing is imported

      Examples:
        | entry          | problem                                         |
        | attachment     | named with a folder path                        |
        | attachment     | named for a different thread                    |
        | terminal log   | named with a folder path                        |
        | terminal log   | named for a different thread                    |

    @mc
    Scenario: An import never replaces a different file the destination already has
      Given "desktop" already has a file under the name of one of the thread file's attachments
      And its contents differ from the attachment's
      When the user imports the file on "desktop"
      Then the user is told the attachment already exists with different contents
      And nothing is imported
      And the file "desktop" had is untouched

    @mc
    Scenario: A file the destination already has with the same contents is reused
      Given "desktop" already has an identical copy of one of the thread file's attachments
      When the user imports the file on "desktop"
      Then "Alpha" is listed under "desktop" with all its attachments
      And the identical copy is not written again

    @mc
    Scenario: An import that fails part way leaves the destination as it was
      Given the destination cannot take the thread's events after its files were copied
      When the user imports the file on "desktop"
      Then the user is told the import failed
      And the attachments and terminal scrollback the import copied are removed
      And the checkpoints and the agent's session the import placed are removed
      And "desktop" lists no thread "Alpha"

    @mc @plugin-opencode
    Scenario Outline: An import never changes an OpenCode session the destination already has
      Given "laptop" has OpenCode <version> and "desktop" has OpenCode <version>
      And "Alpha" runs on OpenCode with a native session on "laptop"
      And OpenCode on "desktop" has an older copy of the session, in another folder
      But OpenCode on "desktop" wrongly says it has no such session, and fails to import one
      When the user imports "alpha.hal-c2-thread" on "desktop" into the project "shop"
      Then OpenCode on "desktop" still has its own copy of the session, as it was
      And on the next message a new OpenCode session starts on "desktop" with the handoff

      Examples:
        | version |
        | 1       |
        | 2       |

    @mc @plugin-opencode
    Scenario Outline: An import that fails part way removes the OpenCode session it placed
      Given "laptop" has OpenCode <version> and "desktop" has OpenCode <version>
      And "Alpha" runs on OpenCode with a native session on "laptop"
      And the destination cannot take the thread's events after its files were copied
      When the user imports the file on "desktop"
      Then the user is told the import failed
      And the session the import placed in OpenCode on "desktop" is removed
      And "desktop" lists no thread "Alpha"

      Examples:
        | version |
        | 1       |
        | 2       |

    # OpenCode 1 only: OpenCode 2 refuses to import a session it was given meanwhile.
    @mc @plugin-opencode
    Scenario: Of two imports at once, one that OpenCode stops part way never removes the session of the other
      Given "laptop" has OpenCode 1 and "desktop" has OpenCode 1
      And "Alpha" runs on OpenCode with a native session on "laptop"
      And the file "alpha.hal-c2-thread" was exported from "laptop"
      And an import of the file on "desktop" waits for OpenCode, which will stop part way
      When the user imports the file on "desktop" into the project "shop"
      And the destination cannot take the thread's events after its files were copied
      And the waiting import goes on
      Then "Alpha" on "desktop" continues no session that OpenCode there lacks
      And on the next message a new OpenCode session starts on "desktop" with the handoff

    @mc
    Scenario: An import of the previous server's file that fails part way leaves the destination as it was
      Given a thread file exported by the previous server
      And the destination cannot take the thread's events after its files were copied
      When the user imports the file on "desktop"
      Then the user is told the import failed
      And the attachments and terminal scrollback the import copied are removed
      And "desktop" keeps none of the thread's events
      And "desktop" lists no thread "Legacy"

    @backlog @mc
    Scenario: An import keeps a copy of the destination's stored data from before it
      When the user imports the file on "desktop"
      Then the user is told where the copy of "desktop"'s data from before the import was kept
      And only the owner can read the copy

    @backlog @shared
    Scenario: Exporting a thread from the app
      When the user exports "Alpha" to a file
      Then the user is offered a place to save or share the file
      And "Alpha" stays where it is

    @backlog @shared
    Scenario: Importing a thread file from the app
      Given the user has the file "alpha.hal-c2-thread"
      When the user imports it into "shop" on "desktop"
      Then "Alpha" opens on "desktop"
      And the user is told whether the agent continues its own session
