# Sources:
#   https://github.com/pingdotgg/t3code/pull/38968
#   https://github.com/pingdotgg/t3code/pull/37475
#   https://github.com/pingdotgg/t3code/pull/37426
#   https://github.com/pingdotgg/t3code/pull/28616
#   https://github.com/pingdotgg/t3code/pull/24080
#   https://github.com/pingdotgg/t3code/pull/31825
#   https://github.com/pingdotgg/t3code/pull/24610
#   https://github.com/pingdotgg/t3code/pull/21500
#   https://github.com/pingdotgg/t3code/pull/20996
#   https://github.com/pingdotgg/t3code/pull/15607
#   https://github.com/pingdotgg/t3code/pull/15430
#   https://github.com/pingdotgg/t3code/pull/19630
#   https://github.com/pingdotgg/t3code/pull/19617
#   https://github.com/pingdotgg/t3code/pull/19355
#   packages/qml/HalC2/Bricks/SidebarThreadRow.qml (status words, recede, relative age)
#   apps/desktop-qt/tests/tst_SidebarThreadRow.qml
#   apps/desktop-qt/tests/tst_SidebarThreadRowHover.qml
#   apps/tui/src/theme.ts (resolveThreadStatus)
#   apps/tui/src/components/Sidebar.tsx
#   apps/web/src/components/Sidebar.logic.ts (thread status priority, project status)
#   apps/web/src/components/ThreadHoverCard.tsx
#   apps/web/src/components/Sidebar.tsx (the hover preview: branch warning, handoff, last error)
#   apps/web/src/hooks/useThreadVisitedMigration.ts
#   packages/contracts/src/shell.ts (thread.markUnread)
#   packages/contracts/src/orchestrationV2.ts (thread.visit, thread.mark-unread, thread.visited, thread.marked-unread)
#   https://github.com/pingdotgg/t3code/pull/13673 (idle shells are not busy)
#   apps/server-ex/lib/hal_c2/orchestration.ex (visit, mark-unread)
#   apps/web/src/components/ChatView.tsx (a visit for the open thread, once per change)
#   apps/desktop-qt/src/native/SidebarController.cpp (visitOpenThread)
#   https://github.com/pingdotgg/t3code/pull/14910
#   https://github.com/pingdotgg/t3code/pull/15114
#   https://github.com/pingdotgg/t3code/pull/15029
#   https://github.com/pingdotgg/t3code/pull/15034
#   https://github.com/pingdotgg/t3code/pull/25368
#   https://github.com/pingdotgg/t3code/pull/21394
#   https://github.com/pingdotgg/t3code/pull/28515
#   https://github.com/pingdotgg/t3code/pull/29814
#   https://github.com/pingdotgg/t3code/pull/28832
#   https://github.com/pingdotgg/t3code/pull/22947
#   https://github.com/pingdotgg/t3code/pull/36559

Feature: Unread and status in the thread list
  Each thread says whether it needs the user, is busy, or has finished work the user has
  not seen yet. Rows that need nothing step back.

  Background:
    Given a connected environment with the thread "Build search" in the project "shop"

  @desktop
  Scenario Outline: A thread row names its state
    Given "Build search" <state>
    When the user looks at the thread list
    Then the row for "Build search" reads "<word>"

    Examples:
      | state                                  | word           |
      | has an agent working                   | Working        |
      | has a queued turn waiting to start     | Queued         |
      | is waiting for an approval             | Needs approval |
      | is waiting for an answer to a question | Needs answer   |
      | has hit a usage limit                  | Limited        |
      | had its last run fail                  | Failed         |
      | woke from a snooze                     | Woke           |
      | finished work the user has not seen    | Done           |

  # Upstream #21394: the phone's rows name the same states as the desktop's.
  @backlog @mobile @priority-high
  Scenario Outline: A phone's thread row names its state
    Given "Build search" <state>
    When the user looks at the thread list on a phone
    Then the row for "Build search" reads "<word>"

    Examples:
      | state                               | word    |
      | has an agent working                | Working |
      | has a queued turn waiting to start  | Queued  |
      | woke from a snooze                  | Woke    |

  # Upstream #21394: Working counts from when the run started, Waiting from when the last
  # one finished, and only the time changes, once a second.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A busy row says how long it has been working
    Given an agent started working in "Build search" 26 seconds ago
    When the user looks at the thread list
    Then the row for "Build search" reads "Working 26s"
    And a second later it reads "Working 27s"

  # Upstream #28832: a new worktree's setup read "Working", and the timer started over when the agent began.
  @backlog @desktop @mobile
  Scenario: A thread setting up its worktree says so before it says Working
    Given "Build search" was started in a new worktree whose setup takes 20 seconds
    When the user looks at the thread list during the setup
    Then the row for "Build search" reads "Setting up" with the time the setup has taken
    When the agent starts working
    Then the row reads "Working" counting from when the agent started

  # Upstream #21394: a wake that passes while the thread is open is seen, so the row does not
  # say Woke when the user goes back.
  @backlog @desktop @mobile
  Scenario: A thread open when its snooze ends does not say Woke afterwards
    Given the user has opened "Build search", which is snoozed until 10:30
    When it is 10:30 and the user goes back to the thread list
    Then the row for "Build search" does not read "Woke"

  @tui
  Scenario Outline: The terminal thread list names the thread's state
    Given "Build search" <state>
    When the user looks at the thread list
    Then the row for "Build search" reads "<label>"

    Examples:
      | state                                  | label            |
      | is waiting for an approval             | Needs approval   |
      | is waiting for an answer to a question | Needs answer     |
      | has a plan ready to review             | Plan ready       |
      | has an agent working                   | Working          |
      | has a worktree being set up            | Setting up       |
      | has a turn queued behind others        | Queued           |
      | is starting its agent session          | Starting         |
      | had its last run fail                  | Failed           |
      | has hit a usage limit                  | Limited          |
      | finished work the user has not seen    | Done             |

  @desktop @mobile @priority-high
  Scenario: The most urgent state wins
    Given "Build search" has an agent working and is waiting for an approval
    When the user looks at the thread list
    Then the row for "Build search" reads "Needs approval"

  # Upstream #21500: a turn blocked only on another thread showed Working.
  @shared @mobile @mc
  Scenario: A turn waiting only on another thread reads Waiting
    Given the agent of "Build search" is waiting on a task it delegated and doing nothing else
    When the user looks at the thread list
    Then the row for "Build search" reads "Waiting"
    And it reads "Working" again once the task ends and the turn carries on
    And an approval or a question still wins over Waiting

  # Upstream #15430: a question the agent asked without waiting for the answer showed Input while
  # it kept working; it shows Input once the run ends, and a secret request still shows Input at once.
  # Upstream #28515: reverses #15430; any question waiting for the user moves the thread out of
  # Working at once, whether or not the agent keeps working.
  @mc @desktop @mobile @tui
  Scenario: A question the agent does not wait on still shows the thread waiting for an answer
    Given "Build search" has an agent working that asked a question it does not wait on
    When the user looks at the thread list
    Then "Build search" is shown as waiting for an answer
    And it is not in the Working section

  @desktop @mobile @backlog-mobile
  Scenario: A project shows the most urgent state of its threads
    Given one thread in "shop" is working and another is waiting for an approval
    When the user looks at the project "shop"
    Then the project shows that a thread needs an approval

  # Upstream #20996: an unseen failed run reads Failed, not Completed
  @backlog @desktop @mobile
  Scenario: A failed run the user has not seen reads Failed
    Given the last run of "Build search" failed and the user has not seen it
    When the user looks at the thread list
    Then the row for "Build search" reads "Failed", not "Done"

  # Upstream #38968: the command palette read Waiting where the thread list read Failed.
  @backlog @desktop
  Scenario: The command palette reads Failed for a failed thread that still watches a pull request
    Given the last run of "Build search" failed and the user has not seen it
    And "Build search" still watches a pull request
    When the user finds "Build search" in the command palette
    Then its entry reads "Failed", not "Waiting"

  # Upstream #20996: Failed outranks Working when states are rolled up
  @backlog @desktop @mobile
  Scenario: A failed thread outranks a working one in its project
    Given one thread in "shop" is working and another had its last run fail
    When the user looks at the project "shop"
    Then the project shows that a thread failed

  # A delegated subagent's thread has no row of its own, so what it waits on
  # shows on the nearest thread that does. Provider-native subagents already
  # ask on their parent. A question the parent's agent can answer marks nothing
  # (timeline/plans-and-subagents.feature); a secret only the user can give.
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A thread whose delegated subagent waits on the user says so
    Given "Build search" delegated a task whose subagent, or its own subagent, <waits>
    When the user looks at the thread list
    Then the row for "Build search" reads "<word>" instead of "Working"
    And the user is alerted "<title>" for "Build search"
    And the composer of "Build search" offers to open the subagent's request
    And "Build search" cannot be snoozed, and wakes if it was snoozed

    Examples:
      | waits                      | word           | title           |
      | is waiting for an approval | Needs approval | Approval needed |
      | is waiting for a secret    | Needs answer   | Input needed    |

  @desktop @mobile
  Scenario: A working thread shows how long it has been working
    Given the agent has been working in "Build search" for 3 minutes
    When the user looks at the thread
    Then the thread shows it has been working for 3 minutes

  @backlog @desktop
  Scenario: A waiting thread shows how long since its turn ended
    Given the agent in "Build search" ended its turn 3 minutes ago and a background monitor will wake it
    When the user looks at the thread list
    Then the row for "Build search" reads "Waiting" and shows 3 minutes

  @desktop @backlog-desktop
  Scenario Outline: An idle thread shows its age
    Given the last activity in "Build search" was <ago>
    When the user looks at the thread list
    Then the row for "Build search" shows "<age>"

    Examples:
      | ago            | age |
      | 20 seconds ago | now |
      | 5 minutes ago  | 5m  |
      | 3 hours ago    | 3h  |
      | 2 days ago     | 2d  |
      | 3 months ago   | 3mo |

  # Upstream #31825: an active row kept aging from the user's last message after the agent
  # replied; the age now counts from the newest message or run activity.
  @backlog @desktop @mobile
  Scenario: A thread's age counts from the agent's latest reply
    Given the user's last message in "Build search" was 40 minutes ago
    And the agent replied 2 minutes ago
    When the user looks at the thread list
    Then the row for "Build search" shows "2m"
    And "Build search" keeps its place in the list

  # Pinning, snoozing, waking and renaming also move the thread's update time; the age
  # does not follow it, as on the web, which counts from messages and run activity.
  @desktop @mobile @backlog-mobile @tui @priority-low
  Scenario: Pinning a thread does not change its age
    Given the last message in "Build search" was 3 hours ago
    When the environment records that "Build search" was pinned just now
    Then the row for "Build search" counts its age from that message

  @desktop @backlog-desktop
  Scenario: The age keeps up while nothing changes
    Given the last activity in "Build search" was 5 minutes ago
    When a minute passes without any update
    Then the row for "Build search" shows "6m"

  @desktop @backlog-desktop
  Scenario: Threads that need nothing step back
    Given "Build search" is idle and read
    And "Fix cart" finished work the user has not seen
    When the user looks at the thread list
    Then "Fix cart" stands out more than "Build search"

  @desktop @backlog-desktop
  Scenario: Pointing at a row does not flash it
    Given the user uses a light theme
    When the user moves the pointer onto "Build search"
    Then the row highlights without flashing gray

  @desktop @backlog-desktop
  Scenario: Moving across a row's actions keeps the row highlighted
    When the user moves the pointer across the actions of "Build search"
    Then the row stays highlighted the whole time

  @mc
  Scenario: Opening a thread marks it read on every device
    Given "Build search" finished work the user has not seen
    When the user opens "Build search" on the desktop
    Then "Build search" is read on the phone too

  @desktop
  Scenario: Reading a thread tells the environment it was seen
    Given "Build search" finished work the user has not seen
    When the user opens "Build search"
    Then the environment is told "Build search" was seen up to its latest work

  # Upstream #25368: a visit to one thread delayed the next thread's visit by up to ten
  # seconds, and leaving that thread sooner left it unread.
  @backlog @desktop @mobile @priority-high
  Scenario: Switching straight to another thread marks it seen at once
    Given "Build search" and "Fix login" both finished work the user has not seen
    When the user opens "Build search" and then switches to "Fix login" within a second
    And the user leaves "Fix login" straight away
    Then the environment is told both threads were seen up to their latest work

  @mc
  Scenario: A late visit from another device does not make a thread unread again
    Given "Build search" was visited at 10:05 on the desktop
    When the phone reports a visit at 10:01
    Then "Build search" stays read as of 10:05

  # Upstream #15607: a thread never opened finished without showing as unread.
  @mc @priority-high
  Scenario: A thread the user never opened is unread when it finishes
    Given a thread was started in the background and the user has not opened it
    When its agent finishes
    Then the thread is unread
    And opening it marks it read

  # Upstream #37475: a turn the user had stopped was listed as Done.
  @backlog @shared
  Scenario: A turn the user stopped does not read Done
    Given the user stopped the running turn of "Build search" and opened another thread at once
    When the turn of "Build search" has ended
    Then the row for "Build search" does not read "Done"
    And it reads "Done" again when a later turn finishes on its own

  # Upstream #15607: imported history and the MC's own maintenance leave a thread's reads unset.
  @mc
  Scenario: A thread imported with its finished history is not unread
    Given a thread was imported with its finished history and nobody has opened it
    When a client lists the environment's threads
    Then the thread is not unread

  @mc
  Scenario: Marking a thread unread
    Given "Build search" is read
    When a client marks "Build search" unread
    Then "Build search" is unread on every device

  # Upstream #37426: the phone's thread menu offers it too.
  @desktop @mobile @priority-high
  Scenario: Marking a thread unread from its menu
    Given "Build search" is read
    When the user marks "Build search" unread
    Then the row for "Build search" reads "Done"

  @backlog @desktop @priority-high
  Scenario: Marking the open thread unread is not undone by still looking at it
    Given the user has "Build search" open and it is read
    When the user marks "Build search" unread
    Then "Build search" stays unread while it remains open
    When the agent adds to "Build search" or the user leaves and opens it again
    Then "Build search" is read

  # Upstream #29814: a read thread reopened within ten minutes sent no visit, so marking it unread
  # was undone at once.
  @backlog @desktop @mobile
  Scenario Outline: Marking a thread unread sticks after it was reopened soon after reading
    Given the user read "Build search", opened another thread, and came back to it within ten minutes
    When <who> marks "Build search" unread
    Then "Build search" stays unread while it remains open

    Examples:
      | who                                |
      | the user                           |
      | the user on another device         |
      | an agent                           |

  @desktop
  Scenario: Marking several threads unread
    Given the user has selected three read threads
    When the user marks the selection unread
    Then all three threads are unread

  @backlog @desktop @mobile
  Scenario: Read state saved by an older client is carried over
    Given this browser remembered which threads the user had seen
    When the user connects to an environment that tracks reads itself
    Then the remembered reads are sent to the environment once

  @desktop
  Scenario: Pointing at a thread previews it
    When the user rests the pointer on "Build search"
    Then a preview shows the thread's project, branch and latest activity

  # The edge flip is proved by apps/desktop/shell/tests/hub/sidebar_row.rs (a_row_preview_never_covers_the_row).
  @desktop @backlog-desktop
  Scenario: The preview stays in the thread list
    When the user rests the pointer on "Build search"
    Then the preview shows under the row, as wide as the thread list at most
    And it never covers the thread beside the list
    When the row is the last one above the window's bottom edge
    Then the preview shows above the row instead, never over it

  @backlog @desktop @priority-low
  Scenario: The preview warns when the checkout is on another branch
    Given "Build search" works on the branch "feature/search"
    And the checkout is on the branch "main"
    When the user rests the pointer on "Build search"
    Then the preview says "You're currently checked out on another branch."

  @backlog @desktop
  Scenario: The preview names the model and the provider instance
    Given the user has two instances of the same provider
    When the user rests the pointer on "Build search"
    Then the preview shows the thread's model and the name of its provider instance

  @backlog @desktop @priority-low
  Scenario: The preview says which providers a thread was handed off from
    Given "Build search" was handed off from Codex to Claude
    When the user rests the pointer on "Build search"
    Then the preview says "Handed off from Codex"

  @backlog @desktop
  Scenario Outline: The preview says why the thread stopped
    Given the last run of "Build search" ended with <failure>
    When the user rests the pointer on "Build search"
    Then the preview says "<told>"

    Examples:
      | failure                    | told                |
      | the provider's usage limit | Usage limit reached |
      | any other error            | Error occurred      |

  @backlog @desktop
  Scenario: The preview says which machine and terminal processes a thread has
    Given "Build search" is on the environment "work" and has two terminal processes running
    When the user rests the pointer on "Build search"
    Then the preview names the machine "work"
    And the preview says "2 terminal processes running"

  # Upstream #13673: zsh prompt helpers made idle shells look busy.
  @mc @desktop @tui @backlog-desktop @priority-high
  Scenario: An idle shell does not make its thread look busy
    Given "Build search" has one terminal waiting at an idle prompt
    Then "Build search" is not shown as busy

  # Review of #1206: telling prompt helpers apart by the shell's name hid real work, such as
  # `bash ./deploy.sh` run in bash; a helper stays in the shell's process group, a command
  # runs in a group of its own.
  @mc @priority-high
  Scenario: A script the shell runs through itself makes its thread look busy
    Given "Build search" has one terminal running a script through its own shell
    Then "Build search" is shown as busy

  @backlog @desktop @priority-low
  Scenario: The preview lists the thread's pull requests
    Given "Build search" is linked to pull requests 12 and 14
    When the user rests the pointer on "Build search"
    Then the preview lists both pull requests with their state

  @shared @backlog-desktop @backlog-mobile
  Scenario: A thread that left a shell running shows its unseen completion
    Given an agent ended its turn leaving only a background shell running
    When the user is in another thread
    Then its row reads Done and unread, not Waiting

  # Upstream #24610: a monitor waits only when the agent marks it as work it waits on.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A left-over dev server does not read as waiting
    Given an agent ended its turn leaving a dev server running
    Then the status strip reads "Running: <command>" with a still dot
    And only subagents and work the agent waits on read "Waiting on" with a pulse
    And Stop is still offered

  @mc @priority-high
  Scenario Outline: A thread whose session was released stops reading Waiting
    Given a <provider> thread ended its turn with background work running in its session
    When the thread is <released>
    Then the background work the session took with it is no longer listed
    And the thread does not read Waiting or offer Stop
    But work a replacement session reported in the meantime stays listed

    Examples:
      | provider | released                         |
      | Claude   | settled                          |
      | Claude   | archived                         |
      | Claude   | released after its session idled |
      | Claude   | settled after its process died   |
      | Claude   | archived after its process died  |

    # An imported thread's source listed work its own runtime ran, which no runtime
    # here owns or ends (#3521).
    Examples: imported
      | provider                 | released |
      | previous server's Claude | settled  |
      | previous server's Claude | archived |

    # Muse ends its subagents with the turn today (#447), so it leaves no work running
    # until "A Muse Code subagent still running when its turn completes answers
    # afterwards" (muse.feature) lands.
    @backlog
    Examples:
      | provider | released |
      | Muse     | settled  |

  # OpenCode's background subagents run on a server its sessions share and can
  # outlive the session, so its list is kept.
  @backlog @mc @priority-low
  Scenario: An OpenCode thread keeps its background work when its session is released
    Given an OpenCode thread ended its turn with a background subagent running
    When the thread is settled
    Then the subagent is still listed

  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Working timers survive background wakes
    Given a thread has been running for 30 minutes
    When a background command finishes and wakes the agent
    Then the Working timer keeps counting from the original start

  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Dismissing Woke clears it on every device
    Given a thread shows Woke
    When the user dismisses it from the pill or the chat banner
    Then it is dismissed on the user's other devices too

  # Upstream #24080: Mark unread brought a dismissed Woke back instead of showing Done.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Marking a thread unread after its wake was dismissed shows Done, not Woke
    Given "Build search" was snoozed, woke, and the user dismissed Woke
    When the user marks "Build search" unread
    Then the row for "Build search" reads "Done"
    And it does not show Woke again until it is snoozed and wakes once more

  # Upstream #22947: an agent continuation queued behind active work started a new run with a
  # fresh clock, so the working timer reset mid-task.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A continuation the agent queued keeps the Working timer of the work it continues
    Given a thread has been working for 2 minutes and the agent queued a continuation behind it
    When the continuation starts on its own
    Then the Working timer keeps counting from when the work started
    But a message the user sends to an idle thread starts a fresh timer

  # Upstream #36559: opening an unread thread while disconnected failed to mark it read and never
  # retried after reconnecting unless another update arrived for that thread.
  @backlog @desktop @mobile
  Scenario: Opening an unread thread while disconnected marks it read after reconnecting
    Given the user opens an unread thread while the connection to its environment is offline
    When the client reconnects and no further activity arrives on that thread
    Then the client retries marking the thread as visited and clears its unread badge

  # Upstream #28616: opening a failed thread left its red Failed badge in the sidebar (and closed
  # project folder dots) even though opening a finished thread cleared its Done badge.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Opening a failed thread clears its Failed badge until a later failure occurs
    Given a background thread fails and shows a Failed badge in the sidebar and on its collapsed project folder
    When the user opens the failed thread
    Then the Failed badge clears and stays cleared across renames or branch changes
    And if a later run on that thread fails, the Failed badge appears again

  # The thread's row carries why its goal stopped (`goalStatus`, HalC2.Projection.Shell). The
  # desktop and phone do not read it: such a thread reads there as if at rest.
  @shared @backlog-desktop @backlog-mobile
  Scenario Outline: A thread at rest says why its goal stopped
    Given no run is active and the thread's goal is <status>
    When the user looks at the thread's row and the thread itself
    Then both read "<word>"
    And nothing about it moves

    Examples:
      | status         | word    |
      | paused         | Paused  |
      | blocked        | Blocked |
      | usage_limited  | Limited |
      | budget_limited | Limited |

  @shared @backlog-desktop @backlog-mobile
  Scenario: A goal's end shows once the user has seen that the last run failed
    Given the thread's last run failed and its goal is blocked
    When the user looks at the thread's row and the thread itself
    Then both read "Failed"
    When the user has seen the failure
    Then both read "Blocked"
