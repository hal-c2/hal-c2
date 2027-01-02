# Sources:
#   https://github.com/pingdotgg/t3code/pull/39835
#   https://github.com/pingdotgg/t3code/pull/36896
#   https://github.com/pingdotgg/t3code/pull/24617
#   https://github.com/pingdotgg/t3code/pull/17789
#   https://github.com/pingdotgg/t3code/pull/15783
#   https://github.com/pingdotgg/t3code/pull/18232
#   https://github.com/pingdotgg/t3code/pull/19937
#   packages/contracts/src/orchestrationV2.ts (thread.auto-settle, thread.settled)
#   https://github.com/pingdotgg/t3code/pull/11846 (per-thread auto-settle switch)
#   packages/contracts/src/settings.ts (sidebarAutoSettleOnMerge, sidebarAutoSettleAfterDays,
#     sidebarAutoSettleKeepPullRequests)
#   apps/server-ex/lib/hal_c2/orchestration/settlement.ex
#   apps/server-ex/lib/hal_c2/orchestration.ex (thread.auto-settle)
#   apps/server/src/orchestration-v2/ (auto-settle reactor)
#   apps/server/src/orchestration-v2/ThreadSettlementService.ts (several pull requests, branch lookups,
#     reused branches, lookup failures, project-only rules)
#   docs/user/thread-sidebar.md
#   https://github.com/pingdotgg/t3code/pull/15355
#   https://github.com/pingdotgg/t3code/pull/15388
#   https://github.com/pingdotgg/t3code/pull/22202
#   https://github.com/pingdotgg/t3code/pull/27468 (only a monitor the agent waits on holds the thread)
#   https://github.com/pingdotgg/t3code/pull/36371
#   https://github.com/pingdotgg/t3code/pull/34953
Feature: Threads settle on their own
  A thread that is done, because its pull request merged or closed or because
  nobody has touched it for days, settles itself. Anything that shows the thread
  still needs attention keeps it active.

  Background:
    Given an MC with a project "demo"
    And auto-settle after 3 days and auto-settle on merge are on

  @mc
  Scenario: A quiet thread settles after the configured number of days
    Given thread "t1" finished its last turn 4 days ago
    When the MC sweeps for threads to settle
    Then thread "t1" is settled
    And its settled time is its last user activity

  @mc
  Scenario: A thread quiet for less than the configured days stays active
    Given thread "t1" finished its last turn 2 days ago
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled

  # Upstream #15783: an empty thread settles from its creation time
  @mc
  Scenario: A thread nobody ever wrote in settles from when it was made
    Given thread "t1" was made 4 days ago and has no message or run
    When the MC sweeps for threads to settle
    Then thread "t1" is settled
    And its settled time is when it was made

  @mc
  Scenario: A thread whose pull request merged settles
    Given thread "t1" links a pull request that merged after the user last worked in it
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  @mc
  Scenario: A thread whose pull request closed settles
    Given thread "t1" links a pull request that closed after the user last worked in it
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  # Upstream #19937: Bitbucket pull requests settle their thread at the time Bitbucket recorded.
  @mc
  Scenario Outline: A thread whose Bitbucket pull request <outcome> settles
    Given a thread linked to a Bitbucket pull request
    When Bitbucket reports the pull request <outcome>
    Then the thread settles, judged by the time Bitbucket recorded the pull request closing

    Examples:
      | outcome  |
      | merged   |
      | declined |

  # Upstream #19937: a merge Bitbucket has not timed yet is read again.
  @mc
  Scenario: A Bitbucket merge without a merge time yet is read again
    Given a thread linked to a Bitbucket pull request
    When Bitbucket reports the pull request merged but gives no merge time yet
    Then the thread stays active
    And it settles once Bitbucket gives the merge time

  # Upstream #19937: until Bitbucket times the merge, nothing else settles the thread,
  # since a settled thread's links are no longer read.
  @mc
  Scenario: A Bitbucket merge without a merge time yet keeps a quiet thread active
    Given a thread linked to a Bitbucket pull request, quiet for 4 days
    When Bitbucket reports the pull request merged but gives no merge time yet
    Then the thread stays active

  @mc
  Scenario: Another pull request does not settle a thread whose Bitbucket merge has no time yet
    Given a thread linked to a Bitbucket pull request
    And Bitbucket reports the pull request merged but gives no merge time yet
    When another pull request of the thread closes after the user last worked in it
    Then the thread stays active

  # hal-c2#3226: that the pull request is done is enough, whatever its checks said.
  @mc
  Scenario Outline: A thread whose Azure DevOps pull request <outcome> settles although its checks cannot be read
    Given a thread linked to an Azure DevOps pull request whose checks cannot be read
    When Azure DevOps reports the pull request <outcome>
    Then the thread settles, judged by the time Azure DevOps recorded the pull request closing

    Examples:
      | outcome |
      | merged  |
      | closed  |

  @mc
  Scenario: A merged pull request does not settle the thread when settle-on-merge is off
    Given auto-settle on merge is off
    And thread "t1" links a pull request that merged an hour ago
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled

  @mc
  Scenario: A pull request that merged before the user's last message does not settle the thread
    Given thread "t1" links a pull request that merged yesterday
    And the user sent a message in "t1" today
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled

  # Upstream #18232: a pull request already finished when it was linked does not settle the thread.
  @mc
  Scenario: A pull request that was already finished when linked does not settle the thread
    Given thread "t1" is working
    When a pull request that merged an hour ago is linked to "t1"
    And the MC sweeps for threads to settle
    Then thread "t1" is not settled

  # Upstream #24617: a linked open pull request skipped the inactivity rule, whatever
  # "Keep threads with a PR" (`sidebarAutoSettleKeepPullRequests`, off unless turned on) said.
  @mc
  Scenario Outline: An open pull request keeps a quiet thread active only when the user keeps such threads
    Given the MC settles threads after 3 days of inactivity
    And "Keep threads with a PR" is <keep>
    And thread "t1" links an open pull request
    And thread "t1" finished its last turn 10 days ago
    When the MC sweeps for threads to settle
    Then thread "t1" <outcome>

    Examples:
      | keep | outcome          |
      | on   | is not settled   |
      | off  | is settled       |

  @mc
  Scenario: A linked pull request that has not synced yet keeps the thread active
    Given thread "t1" links a pull request whose state is not known yet
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled

  # docs/user/thread-sidebar.md says pinning does not prevent automatic settlement, but
  # both apps/server-ex settlement.ex and apps/server ThreadSettlementService.ts skip
  # pinned threads, as the "is pinned" row below records. HAL-C2 keeps the code's
  # behaviour; the docs line is stale. User view: threads/settle.feature.
  @mc
  Scenario Outline: A thread that still needs attention never auto-settles
    Given thread "t1" finished its last turn 10 days ago
    And thread "t1" <condition>
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled

    Examples:
      | condition                                        |
      | is archived                                      |
      | was settled or unsettled by the user             |
      | is pinned                                        |
      | waits on an approval or a question               |
      | has a running turn                               |
      | has background tasks still running               |
      | received a message less than two minutes ago     |
      | is snoozed and has not woken since               |

  # Upstream #39835: a thread settled while a dev server still ran in its terminal.
  @backlog @mc
  Scenario: A thread whose terminal still runs a command does not auto-settle
    Given thread "t1" finished its last turn 10 days ago
    And a dev server is running in a terminal of "t1"
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled
    But a terminal that only waits at its prompt does not hold it back

  # Upstream #22202: only a failure wakes a snoozed thread early. A run that finished is the
  # agent working on, so the snooze still holds.
  @mc
  Scenario: A snoozed thread that woke because a run failed after the snooze can settle
    Given thread "t1" was snoozed and a run failed after the snooze
    And its linked pull request merged after that
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  # Upstream #22202
  @mc
  Scenario: A run that finished after the snooze does not wake a snoozed thread for settling
    Given thread "t1" was snoozed and a turn completed after the snooze
    And its linked pull request merged after that
    When the MC sweeps for threads to settle
    Then thread "t1" is still snoozed and not settled

  # Upstream #17789: interrupted runs woke a snoozed thread for settling.
  @mc
  Scenario: An interrupted run does not wake a snoozed thread for settling
    Given thread "t1" was snoozed and a run was interrupted after the snooze
    And its linked pull request merged after that
    When the MC sweeps for threads to settle
    Then thread "t1" is still snoozed and not settled

  # Upstream #11846: per-thread auto-settle switch
  @mc
  Scenario: A thread with auto-settle disabled is never settled on its own
    Given thread "t1" has auto-settle disabled
    And thread "t1" finished its last turn 2 days ago
    And thread "t1" links a pull request that merged an hour ago
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled

  # Upstream #11846: per-thread auto-settle switch
  @mc
  Scenario: Disabled auto-settle survives a manual settle and un-settle
    Given thread "t1" has auto-settle disabled
    When the user settles "t1" and then un-settles it
    Then "t1" still has auto-settle disabled

  @mc
  Scenario: A project override replaces the global auto-settle settings
    Given project "demo" sets auto-settle after 1 day
    And thread "t1" finished its last turn 2 days ago
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  @mc
  Scenario: The MC re-sweeps when the settings change
    Given thread "t1" finished its last turn 2 days ago
    When the user changes auto-settle to 1 day
    Then thread "t1" is settled without waiting for the next periodic sweep

  @mc
  Scenario: The MC sweeps periodically
    Given thread "t1" becomes eligible to settle
    When a minute passes
    Then thread "t1" is settled

  @mc
  Scenario: Auto-settle is refused when the thread changed after the snapshot it was based on
    Given the MC decided to settle "t1" from a snapshot
    And thread "t1" was updated after that snapshot
    When the auto-settle command runs
    Then the command is refused
    And thread "t1" is not settled

  @mc
  Scenario: Auto-settle never overrides the user's own settle decision
    Given the user unsettled "t1"
    When an auto-settle command for "t1" runs
    Then the command is refused
    And thread "t1" stays active by override

  @mc
  Scenario: Unsettling an auto-settled thread keeps it active on later sweeps
    Given thread "t1" was auto-settled
    When a client unsettles "t1"
    And the MC sweeps for threads to settle
    Then thread "t1" is not settled

  @mc
  Scenario: A closed pull request settles the thread even when settle-on-merge is off
    Given auto-settle on merge is off
    And thread "t1" links a pull request that closed after the user last worked in it
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  @mc
  Scenario: One open pull request among several linked ones keeps the thread active
    Given thread "t1" links a pull request that merged an hour ago and another that is still open
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled

  @mc
  Scenario: With several finished pull requests the one that finished last decides
    Given thread "t1" links a pull request that merged before the user's last message
    And thread "t1" links another pull request that merged after it
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  @mc
  Scenario: A thread with no linked pull request settles from the merged one on its branch
    Given thread "t1" is on a branch whose pull request merged after the user last worked in it
    And thread "t1" links no pull request
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  @mc
  Scenario: The branch's pull request is looked up in the project folder when the worktree is gone
    Given thread "t1" is on a branch whose pull request merged after the user last worked in it
    And the worktree of "t1" has been removed
    When the MC sweeps for threads to settle
    Then the pull request is looked up from the folder of "demo"
    And thread "t1" is settled

  # A branch name used again for new work: the old merge must not settle it.
  @mc
  Scenario: A new open pull request on the branch keeps the thread active after the old one merged
    Given the pull request of "t1" merged after the user last worked in it
    And the branch of "t1" now has a new open pull request in the repository of "demo"
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled

  @mc
  Scenario: A merge settles only the threads of that pull request
    Given thread "t1" belongs to pull request 7 and thread "t2" to pull request 8, both open
    When the MC learns pull request 7 merged
    Then thread "t1" is settled without waiting for the next periodic sweep
    And thread "t2" is not settled

  @mc
  Scenario: A quiet thread settles although its pull request cannot be looked up
    Given thread "t1" finished its last turn 4 days ago
    And the source control host cannot be reached
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  @mc
  Scenario: One failed pull request lookup does not stop the rest of the sweep
    Given the pull request of "t1" cannot be looked up
    And thread "t2" links a pull request that merged after the user last worked in it
    When the MC sweeps for threads to settle
    Then thread "t1" is not settled
    And thread "t2" is settled

  @mc
  Scenario: A project that turns settling on is swept although the environment has it off
    Given auto-settle after days and auto-settle on merge are both off for the environment
    And project "demo" sets auto-settle after 1 day
    And thread "t1" finished its last turn 2 days ago
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  @mc
  Scenario: A message whose turn failed to start does not hold the thread
    Given the user sent a message in "t1" a minute ago and its turn failed to start
    And the linked pull request of "t1" merged after that message
    When the MC sweeps for threads to settle
    Then thread "t1" is settled

  # Upstream #15355: Stop ends a dev server left running before a provider switch. Upstream
  # #27468 later made a monitor hold only when the agent marked it as work it waits on
  # (hal_c2_background_wait), as a command does.
  @mc @plugin-codex
  Scenario: Stop ends a dev server left by another provider
    Given a thread moved from one provider to another left a dev server running
    When the user stops the running command
    Then every provider session of the thread holding background work is interrupted
    And a command left running no longer keeps the thread from settling, though subagents and the monitors the agent waits on do

  # Upstream #15388: merged threads settle even after the agent wakes on its own
  @mc
  Scenario: An agent waking on its own does not undo a merge settle
    Given a thread's pull request merged and later an agent notification started a turn
    When settle on merge is evaluated
    Then it compares against the last message the user wrote, so the thread settles
    And a message the user writes after the merge keeps it active

  # Upstream #36896: a self-settle survives a queued message steered into the turn.
  @mc @shared @priority-high @backlog-desktop @backlog-mobile
  Scenario: Sending a queued message into the current turn preserves its pending settle
    Given the agent asked to settle the thread after this turn
    When the user sends a queued message into that turn and the turn ends
    Then the thread settles

  # Upstream #36371: each auto-settle and PR-discovery sweep reread every due idle branch without
  # a pull request in one burst, causing spikes when many idle branches existed.
  @mc @priority-low
  Scenario: Auto-settle caps how many due idle branches without a pull request are rechecked per tick
    Given a workspace has many idle branches without an associated pull request that are all due for discovery
    When an auto-settle sweep tick runs
    Then the sweep rechecks only a bounded batch of those idle branches per tick and leaves the rest for later ticks

  # Upstream #34953: the settlement sweep re-polled quiet open pull requests on every pass instead
  # of backing off to 5 minutes until activity, merge, or a manual refresh occurs.
  @backlog @mc @priority-low
  Scenario: Settlement sweep checks quiet open pull requests at most once every five minutes
    Given a thread is linked to an open pull request whose state has not changed
    When settlement sweeps run repeatedly within five minutes
    Then the sweep skips re-reading the quiet pull request until five minutes elapse, the user refreshes, or the pull request settles
